package dev.gabkit.glue;

import android.app.Activity;

import com.google.android.gms.games.GamesSignInClient;
import com.google.android.gms.games.PlayGames;

/**
 * Play Games Services v2 sign-in for gk_auth (docs/auth.md, docs/host.md "Identity"). Asks for a one-time server auth
 * code the game server exchanges for the player's Play Games identity. Native code (host/src/identity_android.zig)
 * calls {@link #requestServerAuthCode} from the SDL thread and drains {@link #poll()}; the answer is one record,
 * {@code play_games_code} (code) or {@code play_games_error} (reason).
 */
public final class GkIdentity {
    private static final GkQueue QUEUE = new GkQueue();

    private GkIdentity() {}

    /** Next record for the game thread, or null. */
    public static byte[] poll() {
        return QUEUE.poll();
    }

    /**
     * Signs the player in to Play Games if needed (Play Games signs in automatically on most devices, and shows its
     * own prompt otherwise), then requests the server auth code for {@code serverClientId}, the OAuth 2.0 web client id
     * of the game server's Play Games project.
     */
    public static void requestServerAuthCode(String serverClientId, boolean forceRefresh) {
        GkContext.ui(() -> {
            Activity activity = GkContext.activity();
            if (activity == null) {
                QUEUE.push("play_games_error", "no_activity");
                return;
            }
            GamesSignInClient client = PlayGames.getGamesSignInClient(activity);
            client.isAuthenticated().addOnCompleteListener(check -> {
                if (check.isSuccessful() && check.getResult().isAuthenticated()) {
                    requestCode(client, serverClientId, forceRefresh);
                } else {
                    client.signIn().addOnCompleteListener(signIn -> {
                        if (signIn.isSuccessful() && signIn.getResult().isAuthenticated()) requestCode(client, serverClientId, forceRefresh);
                        else QUEUE.push("play_games_error", "sign_in_failed");
                    });
                }
            });
        });
    }

    private static void requestCode(GamesSignInClient client, String serverClientId, boolean forceRefresh) {
        client.requestServerSideAccess(serverClientId, forceRefresh).addOnCompleteListener(task -> {
            if (task.isSuccessful() && task.getResult() != null && !task.getResult().isEmpty()) QUEUE.push("play_games_code", task.getResult());
            else QUEUE.push("play_games_error", "no_server_code");
        });
    }
}
