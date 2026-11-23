// GabKit iOS identity: Game Center identity verification for gk_auth's `game_center` PlatformIdentity (docs/auth.md).
// The record is `game_center` (team player id, bundle id, public key URL, signature, salt, timestamp) or
// `game_center_error` (reason). unverified: iOS compile and the timestamp unit (Apple documents a UInt64; gk_auth takes
// it as the server verifies it, in milliseconds).

import Foundation
import GameKit
import UIKit

private let queue = GkRecordQueue()

private func fetch(_ player: GKLocalPlayer) {
    player.fetchItems(forIdentityVerificationSignature: { url, signature, salt, timestamp, error in
        guard error == nil, let url = url, let signature = signature, let salt = salt else {
            queue.push(["game_center_error", error == nil ? "no_signature" : "fetch_failed"])
            return
        }
        queue.push([
            "game_center", player.teamPlayerID, Bundle.main.bundleIdentifier ?? "", url.absoluteString,
            signature.base64EncodedString(), salt.base64EncodedString(), String(timestamp),
        ])
    })
}

@_cdecl("gk_identity_request_game_center")
public func gk_identity_request_game_center() {
    DispatchQueue.main.async {
        let player = GKLocalPlayer.local
        if player.isAuthenticated {
            fetch(player)
            return
        }
        player.authenticateHandler = { controller, error in
            if let controller = controller {
                // Game Center asks for a sign-in screen: present it over the key window's top controller.
                let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
                var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
                while let presented = top?.presentedViewController { top = presented }
                top?.present(controller, animated: true)
            } else if player.isAuthenticated {
                fetch(player)
            } else {
                queue.push(["game_center_error", error == nil ? "not_authenticated" : "sign_in_failed"])
            }
        }
    }
}

@_cdecl("gk_identity_poll")
public func gk_identity_poll(_ out: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int64 {
    queue.poll(out, capacity)
}
