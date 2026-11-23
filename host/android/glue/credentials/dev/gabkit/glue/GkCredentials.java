package dev.gabkit.glue;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.security.GeneralSecurityException;
import java.security.KeyStore;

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
 * Calls are synchronous on the game thread (a Keystore operation takes a few milliseconds): gk_auth wants the blob
 * persisted before it acts on the session.
 */
public final class GkCredentials {
    private static final String TAG = "GabKit";
    private static final String KEY_ALIAS = "gabkit.credential.v1";
    private static final String FILE = "gabkit-credential.bin";
    private static final String KEYSTORE = "AndroidKeyStore";
    private static final int VERSION = 1;
    private static final int IV_BYTES = 12;
    private static final Object LOCK = new Object();

    private GkCredentials() {}

    private static File file() {
        return new File(GkContext.context().getNoBackupFilesDir(), FILE);
    }

    private static SecretKey key(boolean create) throws GeneralSecurityException, IOException {
        KeyStore store = KeyStore.getInstance(KEYSTORE);
        store.load(null);
        if (store.containsAlias(KEY_ALIAS)) return (SecretKey) store.getKey(KEY_ALIAS, null);
        if (!create) return null;
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
        generator.init(new KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build());
        return generator.generateKey();
    }

    /** The stored blob, or null when there is none or it cannot be read (a corrupt file is deleted). */
    public static byte[] load() {
        synchronized (LOCK) {
            File file = file();
            if (!file.isFile()) return null;
            try {
                byte[] data = new byte[(int) file.length()];
                try (FileInputStream in = new FileInputStream(file)) {
                    int read = 0;
                    while (read < data.length) {
                        int n = in.read(data, read, data.length - read);
                        if (n < 0) break;
                        read += n;
                    }
                    if (read != data.length) throw new IOException("short read");
                }
                if (data.length < 1 + IV_BYTES + 16 || data[0] != VERSION) throw new IOException("bad header");
                SecretKey key = key(false);
                if (key == null) throw new GeneralSecurityException("key missing");
                Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
                cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, data, 1, IV_BYTES));
                return cipher.doFinal(data, 1 + IV_BYTES, data.length - 1 - IV_BYTES);
            } catch (GeneralSecurityException | IOException failure) {
                // Key lost (reinstall, lock screen reset) or file damaged: the credential cannot come back.
                Log.w(TAG, "Stored credential is unreadable and was dropped: " + failure.getClass().getSimpleName());
                file.delete();
                return null;
            }
        }
    }

    /** Replaces the stored blob atomically. False when it could not be written. */
    public static boolean store(byte[] blob) {
        synchronized (LOCK) {
            File file = file();
            File temp = new File(file.getPath() + ".tmp");
            try {
                Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
                cipher.init(Cipher.ENCRYPT_MODE, key(true)); // the Keystore picks a fresh IV for every encryption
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
            } catch (GeneralSecurityException | IOException failure) {
                Log.w(TAG, "Could not store the credential: " + failure.getClass().getSimpleName());
                temp.delete();
                return false;
            }
        }
    }

    /** Deletes the stored blob and its key. */
    public static void clear() {
        synchronized (LOCK) {
            file().delete();
            try {
                KeyStore store = KeyStore.getInstance(KEYSTORE);
                store.load(null);
                if (store.containsAlias(KEY_ALIAS)) store.deleteEntry(KEY_ALIAS);
            } catch (GeneralSecurityException | IOException failure) {
                Log.w(TAG, "Could not delete the credential key: " + failure.getClass().getSimpleName());
            }
        }
    }
}
