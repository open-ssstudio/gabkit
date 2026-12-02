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
        // A freeze: two frames, one in a module whose name has a '+', one outside every module; then its end.
        GkFirebase.recordFreeze("stalled 5000 ms\u001flibmain.so+0x1a2b 3f9c01ab\u001flibc++_shared.so+0x10 \u001f?+0x7f00 "
            .getBytes(StandardCharsets.UTF_8));
        GkFirebase.recordFreeze("no stack\u001f".getBytes(StandardCharsets.UTF_8));
        GkFirebase.freezeEnded(7250);
        GkFirebase.recordError("x\u001fy".getBytes(StandardCharsets.UTF_8));
        if (!GkFirebaseCrashlytics.DONE.await(10, TimeUnit.SECONDS)) throw new AssertionError("worker never ran");
        String want = "prop gk_channel=beta;exits;collection false;crash collection true;consent true;collection true;"
            + "prop gk_channel=beta;crash collection false;ad 0.5;crash key gk_scene=hall;crash user acct-1;"
            + "freeze stalled 5000 ms [libmain.so 0x1a2b 3f9c01ab -2] [libc++_shared.so 0x10 null -2] [? 0x7f00 null -2];"
            + "freeze no stack [gabkit freeze native -2];freeze ended 7250;error x:y;";
        String got = GkLogStub.calls.toString();
        if (!got.equals(want)) throw new AssertionError("got  " + got + "\nwant " + want);
        // How an earlier run ended: the stuck-app reasons are non-fatals, the rest log lines.
        // Only while the app was visible (foreground 100, visible 200) or a reported freeze had not ended.
        for (int reason : new int[] {2, 6, 9, 13, 14}) {
            if (!GkFirebase.classifyExit(reason, 100, false) || !GkFirebase.classifyExit(reason, 200, false)
                || !GkFirebase.classifyExit(reason, 400, true))
                throw new AssertionError("exit reason " + reason + " should be a non-fatal");
            if (GkFirebase.classifyExit(reason, 400, false))
                throw new AssertionError("exit reason " + reason + " of a cached app should be a log line");
        }
        for (int reason : new int[] {0, 1, 3, 4, 5, 10, 11, 16, 99}) {
            if (GkFirebase.classifyExit(reason, 100, true)) throw new AssertionError("exit reason " + reason + " should be a log line");
        }
        String line = GkFirebase.exitLine(6, 0, 100, "user request after error: Input dispatching timed out", true);
        String wantLine = "anr status=0 importance=100 description=user request after error: Input dispatching timed out during_freeze=true";
        if (!line.equals(wantLine)) throw new AssertionError("got  " + line + "\nwant " + wantLine);
        if (!GkFirebase.exitReason(99).equals("reason_99")) throw new AssertionError("unknown reason " + GkFirebase.exitReason(99));
        System.out.println("GkFirebase: ok");
    }
}
