package dev.gabkit.glue;

import android.content.Context;
import android.os.Build;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyProperties;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.security.GeneralSecurityException;
import java.security.Key;
import java.security.KeyStore;

import javax.crypto.AEADBadTagException;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/**
 * Credential blob storage for gk_auth's store_credential commands (docs/auth.md). The blob is encrypted with an
 * AES-256-GCM key that lives in the Android Keystore (never extractable) and written to an app-private file in the
 * no-backup directory, so a restored backup cannot carry a blob whose key is gone. File format: version byte 1, 12-byte
 * IV, ciphertext with the GCM tag. EncryptedSharedPreferences is deprecated, hence this.
 *
 * The save-signing key (docs/formats/save.md "Signed saves", docs/engine.md "Saves") is a second, separate entry: its
 * own Keystore alias and file, so signing out, which deletes the session entry, never touches it. It is 32 random bytes
 * made by the game's native side, stored with the same scheme.
 *
 * Calls are synchronous on the game thread (a Keystore operation is assumed to take a few milliseconds; not measured): gk_auth wants the blob
 * persisted before it acts on the session.
 */
public final class GkCredentials {
    private static final String TAG = "GabKit";
    private static final String KEY_ALIAS = "gabkit.credential.v1";
    private static final String FILE = "gabkit-credential.bin";
    private static final String PROBE_ALIAS = "gabkit.probe";
    private static final String SAVE_KEY_ALIAS = "gabkit.savekey.v1";
    private static final String SAVE_KEY_FILE = "gabkit-savekey.bin";
    private static final int SAVE_KEY_BYTES = 32;
    private static final String KEYSTORE = "AndroidKeyStore";
    private static final int VERSION = 1;
    private static final int IV_BYTES = 12;
    private static final Object LOCK = new Object();

    private GkCredentials() {}

    private static File file(String name) {
        return new File(GkContext.context().getNoBackupFilesDir(), name);
    }

    private static KeyGenParameterSpec.Builder spec(String alias) {
        return new KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256);
    }

    /**
     * The key for `alias`; null only when the Keystore confirmed it is missing (then `create` makes it). Any Keystore error
     * throws, and the callers treat a throw as "cannot be read now". `containsAlias` is not used: it answers false on an
     * error, so a busy Keystore looked like a lost key and the file was deleted.
     */
    private static SecretKey key(String alias, boolean create) throws GeneralSecurityException, IOException {
        KeyStore store = KeyStore.getInstance(KEYSTORE);
        store.load(null);
        Key found = store.getKey(alias, null);
        if (found != null) return (SecretKey) found;
        confirmMissing(store, alias);
        if (!create) return null;
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
        generator.init(spec(alias).build());
        return generator.generateKey();
    }

    /**
     * Android 12 and later: a null key is a missing key, errors throw. Android 10 and 11 also answer null while the Keystore
     * service is down, so a missing key must be proved: a second read still finds nothing, and the service can make and
     * delete a throwaway key. Anything else throws, which reads as "unavailable": nothing is deleted or replaced.
     */
    private static void confirmMissing(KeyStore store, String alias) throws GeneralSecurityException, IOException {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) return;
        if (store.getKey(alias, null) != null) throw new IOException("keystore answers inconsistently");
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
        generator.init(spec(PROBE_ALIAS).build());
        generator.generateKey();
        // Deleting on this same `store` object is the step that proves the service answers: its call is the one that must succeed.
        store.deleteEntry(PROBE_ALIAS);
    }

    private static final byte[] NONE = new byte[0];

    /**
     * The stored blob; an empty array when there is none; null when storage cannot be read right now (the game retries
     * later and never treats null as "no credential"). A file is deleted only on proof that it can never be read
     * again: a bad header, a GCM tag mismatch, an invalidated or missing key. Any other failure (Keystore provider
     * errors, I/O errors, a locked store) is transient and leaves the file alone.
     */
    public static byte[] load() {
        synchronized (LOCK) {
            return load(KEY_ALIAS, FILE);
        }
    }

    private static byte[] load(String alias, String name) {
        File file = file(name);
        if (!file.isFile()) return NONE;
        byte[] data;
        try {
            data = new byte[(int) file.length()];
            try (FileInputStream in = new FileInputStream(file)) {
                int read = 0;
                while (read < data.length) {
                    int n = in.read(data, read, data.length - read);
                    if (n < 0) break;
                    read += n;
                }
                if (read != data.length) return unavailable("short read");
            }
        } catch (IOException | RuntimeException failure) {
            return unavailable(failure.getClass().getSimpleName());
        }
        if (data.length < 1 + IV_BYTES + 16 || data[0] != VERSION) return dead(file, "bad header");
        try {
            SecretKey key = key(alias, false);
            if (key == null) return dead(file, "key missing");
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, data, 1, IV_BYTES));
            return cipher.doFinal(data, 1 + IV_BYTES, data.length - 1 - IV_BYTES);
        } catch (KeyPermanentlyInvalidatedException failure) {
            return dead(file, "key invalidated");
        } catch (AEADBadTagException failure) {
            return dead(file, "authentication failed");
        } catch (GeneralSecurityException | IOException | RuntimeException failure) {
            return unavailable(failure.getClass().getSimpleName());
        }
    }

    private static byte[] unavailable(String reason) {
        Log.w(TAG, "Stored credential is unavailable, will retry: " + reason);
        return null;
    }

    private static byte[] dead(File file, String reason) {
        Log.w(TAG, "Stored credential can never be read and was dropped: " + reason);
        file.delete();
        return NONE;
    }

    /** Replaces the stored blob atomically. False when it could not be written. */
    public static boolean store(byte[] blob) {
        synchronized (LOCK) {
            return store(KEY_ALIAS, FILE, blob);
        }
    }

    private static boolean store(String alias, String name, byte[] blob) {
        File file = file(name);
        File temp = new File(file.getPath() + ".tmp");
        try {
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, key(alias, true)); // the Keystore picks a fresh IV for every encryption
            byte[] iv = cipher.getIV();
            byte[] encrypted = cipher.doFinal(blob);
            try (FileOutputStream out = new FileOutputStream(temp)) {
                out.write(VERSION);
                out.write(iv);
                out.write(encrypted);
                out.getFD().sync();
            }
            if (!temp.renameTo(file)) throw new IOException("rename failed");
            return true;
        } catch (GeneralSecurityException | IOException | RuntimeException failure) {
            Log.w(TAG, "Could not store the credential: " + failure.getClass().getSimpleName());
            temp.delete();
            return false;
        }
    }

    /**
     * The save-signing key: 32 bytes, an empty array when there is none (or it can never be read again, which drops the
     * entry: a lost key), null when the Keystore cannot be read right now. The game never makes a new key on null.
     */
    public static byte[] loadSaveKey() {
        synchronized (LOCK) {
            byte[] key = load(SAVE_KEY_ALIAS, SAVE_KEY_FILE);
            if (key == null || key.length == 0) return key;
            if (key.length == SAVE_KEY_BYTES) return key;
            return dead(file(SAVE_KEY_FILE), "save key has the wrong length");
        }
    }

    /** Replaces the save-signing key. False when it could not be written. */
    public static boolean storeSaveKey(byte[] key) {
        synchronized (LOCK) {
            return key != null && key.length == SAVE_KEY_BYTES && store(SAVE_KEY_ALIAS, SAVE_KEY_FILE, key);
        }
    }

    /** Deletes the stored blob and its key. The save-signing key is a separate entry and stays. */
    public static void clear() {
        synchronized (LOCK) {
            file(FILE).delete();
            try {
                KeyStore store = KeyStore.getInstance(KEYSTORE);
                store.load(null);
                store.deleteEntry(KEY_ALIAS);
            } catch (GeneralSecurityException | IOException failure) {
                Log.w(TAG, "Could not delete the credential key: " + failure.getClass().getSimpleName());
            }
        }
    }
}
