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

/// Copies the blob into `out`. Returns its length, -1 when there is none (errSecItemNotFound, or a blob too large to be ours, which is deleted),
/// -2 when the Keychain cannot be read now (errSecInteractionNotAllowed before the first unlock, any other status). The caller retries on -2 and never starts a new guest over it.
@_cdecl("gk_credential_load")
public func gk_credential_load(_ out: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int64 {
    var item: CFTypeRef?
    let status = SecItemCopyMatching(base([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) as CFDictionary, &item)
    if status == errSecItemNotFound { return -1 }
    guard status == errSecSuccess, let data = item as? Data else { return -2 }
    if data.count > capacity {
        // We never store a blob this large (gk_auth caps it), so this one can never be used: dead, not unavailable.
        SecItemDelete(base() as CFDictionary)
        return -1
    }
    data.copyBytes(to: out, count: data.count)
    return Int64(data.count)
}

@_cdecl("gk_credential_store")
public func gk_credential_store(_ bytes: UnsafePointer<UInt8>, _ length: Int) -> Bool {
    let data = Data(bytes: bytes, count: length)
    // Update in place so a failure never leaves the player without the old blob; add when there is none yet.
    let update = SecItemUpdate(base() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if update == errSecSuccess { return true }
    if update != errSecItemNotFound { return false }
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

// The save-signing key (docs/formats/save.md "Signed saves"): 32 bytes in a second Keychain item, this device only, beside a
// marker file that is excluded from backups. A restore to a new phone brings neither the item nor the marker. A restore
// over the same phone or a reinstall can bring the item back without the marker, which loads as "none": the game then makes a
// new key and the saves it finds are `first_seen`. Signing out never touches this item.

private let keyService = "dev.gabkit.savekey"
private let keyLength = 32

private func keyBase(_ extra: [String: Any] = [:]) -> [String: Any] {
    var query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keyService,
        kSecAttrAccount as String: "save",
    ]
    for (key, value) in extra { query[key] = value }
    return query
}

private func markerURL() -> URL? {
    guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
    return dir.appendingPathComponent("gabkit-savekey.marker")
}

/// Copies the key into `out` and returns 32; -1 when there is none (no item, a wrong length, or the item without its marker);
/// -2 when the Keychain cannot be read now. The caller never makes a new key on -2.
@_cdecl("gk_savekey_load")
public func gk_savekey_load(_ out: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int64 {
    var item: CFTypeRef?
    let status = SecItemCopyMatching(keyBase([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) as CFDictionary, &item)
    if status == errSecItemNotFound { return -1 }
    guard status == errSecSuccess, let data = item as? Data else { return -2 }
    if capacity < keyLength { return -2 }
    if data.count != keyLength {
        // We never store another length, so this item can never be our key: dead, not unavailable.
        SecItemDelete(keyBase() as CFDictionary)
        return -1
    }
    guard let marker = markerURL() else { return -2 }
    if !FileManager.default.fileExists(atPath: marker.path) { return -1 }
    data.copyBytes(to: out, count: keyLength)
    return Int64(keyLength)
}

/// The Keychain item goes first and the marker last: a crash in between leaves a key without its marker, which reads as none
/// and makes a new key, never a marker that vouches for a key that was not written.
@_cdecl("gk_savekey_store")
public func gk_savekey_store(_ bytes: UnsafePointer<UInt8>, _ length: Int) -> Bool {
    guard length == keyLength, var marker = markerURL() else { return false }
    let data = Data(bytes: bytes, count: length)
    let update = SecItemUpdate(keyBase() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if update != errSecSuccess {
        if update != errSecItemNotFound { return false }
        let add = keyBase([
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ])
        if SecItemAdd(add as CFDictionary, nil) != errSecSuccess { return false }
    }
    do {
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: marker.path, contents: Data([1])) else { return false }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try marker.setResourceValues(values)
    } catch {
        return false
    }
    return true
}
