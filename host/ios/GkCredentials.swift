// GabKit iOS credential storage for gk_auth (docs/auth.md): one Keychain generic password, readable after the first
// unlock and never migrated to another device or backed up. unverified: iOS compile.

import Foundation
import Security

private let service = "dev.gabkit.credential"
private let account = "session"

private func base(_ extra: [String: Any] = [:]) -> [String: Any] {
    var query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
    ]
    for (key, value) in extra { query[key] = value }
    return query
}

/// Copies the blob into `out`. Returns its length, -1 when there is none or it does not fit.
@_cdecl("gk_credential_load")
public func gk_credential_load(_ out: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int64 {
    var item: CFTypeRef?
    let status = SecItemCopyMatching(base([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) as CFDictionary, &item)
    guard status == errSecSuccess, let data = item as? Data, data.count <= capacity else { return -1 }
    data.copyBytes(to: out, count: data.count)
    return Int64(data.count)
}

@_cdecl("gk_credential_store")
public func gk_credential_store(_ bytes: UnsafePointer<UInt8>, _ length: Int) -> Bool {
    let data = Data(bytes: bytes, count: length)
    SecItemDelete(base() as CFDictionary)
    let add = base([
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ])
    return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
}

@_cdecl("gk_credential_clear")
public func gk_credential_clear() {
    SecItemDelete(base() as CFDictionary)
}
