package dev.gabkit.glue;

import android.util.GkLogStub;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.TimeUnit;

/** GkFirebase's record handling on the JVM (scripts/android-gradle-check.py firebase-java). */
public final class GkFirebaseTest {
    private static void send(String batch) {
        GkFirebase.send(batch.replace('|', '\u001f').replace('/', '\u001e').getBytes(StandardCharsets.UTF_8));
    }

    public static void main(String[] args) throws InterruptedException {
        GkFirebase.start("beta".getBytes(StandardCharsets.UTF_8));
        // Consent first: collection off, then the player accepts. gk_channel is set again once Analytics is on.
        send("k|0|1");
        send("c|1|||/k|1|");
        // An empty field leaves that SDK alone.
        send("k||0");
        GkFirebase.adImpression("n", "f", "u", Double.NaN);
        GkFirebase.adImpression("n", "f", "u", Double.POSITIVE_INFINITY);
        GkFirebase.adImpression("n", "f", "u", -1);
        GkFirebase.adImpression("n", "f", "u", 0.5);
        // Keys and the user id set before the native API is ready.
        GkFirebase.setKey("gk_scene\u001fhall".getBytes(StandardCharsets.UTF_8));
        GkFirebase.setUserId("acct-1\u001f".getBytes(StandardCharsets.UTF_8));
        GkFirebase.recordError("x\u001fy".getBytes(StandardCharsets.UTF_8));
        if (!GkFirebaseCrashlytics.DONE.await(10, TimeUnit.SECONDS)) throw new AssertionError("worker never ran");
        String want = "prop gk_channel=beta;collection false;crash collection true;consent true;collection true;"
            + "prop gk_channel=beta;crash collection false;ad 0.5;crash key gk_scene=hall;crash user acct-1;error x:y;";
        String got = GkLogStub.calls.toString();
        if (!got.equals(want)) throw new AssertionError("got  " + got + "\nwant " + want);
        System.out.println("GkFirebase: ok");
    }
}
