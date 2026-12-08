import Foundation
import Security

public enum KeychainError: Error, Equatable {
    case itemNotFound
    case duplicateItem
    case unexpectedStatus(OSStatus)
    case dataEncodingFailed
}

public struct KeychainStore: Sendable {
    public let accessGroup: String?
    public let service: String

    public init(service: String = "io.moor.Moor", accessGroup: String? = "3VB6MP29FK.io.moor.Moor.shared") {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func set(_ value: String, for account: String) throws {
        guard let data = value.data(using: .utf8) else { throw KeychainError.dataEncodingFailed }
        var query = baseQuery(account: account)
        query[kSecValueData as String] = data
        // Only set on writes. If we included `kSecAttrAccessible` in the
        // match query too, items written under a prior access class would
        // stop matching after an upgrade — users would lose their saved
        // credentials silently.
        applyAccessibleAttribute(to: &query)

        let status = SecItemAdd(query as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            var update = baseQuery(account: account)
            update.removeValue(forKey: kSecAttrAccessGroup as String)
            var attributes: [String: Any] = [kSecValueData as String: data]
            // Refresh the access class on update so items written before
            // this change migrate to the hardened class the first time
            // the user saves a password/passphrase again.
            applyAccessibleAttribute(to: &attributes)
            let updateStatus = SecItemUpdate(update as CFDictionary, attributes as CFDictionary)
            guard updateStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(updateStatus) }
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func string(for account: String) throws -> String {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let string = String(data: data, encoding: .utf8) else {
                throw KeychainError.dataEncodingFailed
            }
            return string
        case errSecItemNotFound:
            throw KeychainError.itemNotFound
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func remove(account: String) throws {
        let query = baseQuery(account: account)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Moves every item under this service to the current access class
    /// (`AfterFirstUnlockThisDeviceOnly`). Items saved by older versions
    /// used the default "when unlocked" class, which the File Provider
    /// extension can't read while the Mac is locked, so Finder sync stopped
    /// whenever the screen locked. Only succeeds while the Mac is unlocked;
    /// safe to call repeatedly.
    @discardableResult
    public func upgradeAccessibility() -> OSStatus {
        var query = baseQuery(account: "")
        query.removeValue(forKey: kSecAttrAccount as String)
        // Same as `set`: updates match without the group attribute.
        query.removeValue(forKey: kSecAttrAccessGroup as String)
        var attributes: [String: Any] = [:]
        applyAccessibleAttribute(to: &attributes)
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            MoorLog.app.error("Keychain accessibility upgrade failed: \(status, privacy: .public)")
        }
        return status
    }

    /// Deletes every item under this store's service. Tests use it to
    /// clean up their throwaway services.
    public func removeAllItems() throws {
        var query = baseQuery(account: "")
        query.removeValue(forKey: kSecAttrAccount as String)
        // The file-based keychain deletes one match per call, so repeat
        // until nothing matches (bounded, in case a delete never sticks).
        for _ in 0..<10_000 {
            let status = SecItemDelete(query as CFDictionary)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        }
    }

    // Internal for @testable access — KeychainStoreTests asserts the
    // data-protection flag is set whenever an access group is configured.
    internal func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup {
            // On macOS, `keychain-access-groups` only silences the
            // cross-process "wants to use your confidential information"
            // prompt when items live in the data-protection keychain.
            // Without this flag items land in the file-based login
            // keychain, which gates every read by a different signed
            // process (here: the File Provider extension).
            query[kSecAttrAccessGroup as String] = accessGroup
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    // Internal for @testable access — callers that write items (add / update)
    // use this so `baseQuery` can stay access-class-agnostic for read/delete.
    internal func applyAccessibleAttribute(to dict: inout [String: Any]) {
        // File Provider extensions wake up in response to Finder I/O even
        // while the screen is locked (after first unlock). The default
        // `WhenUnlocked` class would stall those reads; the extension
        // would surface an opaque "can't reach server" error.
        // `AfterFirstUnlock` unblocks post-login background work.
        // `ThisDeviceOnly` keeps the item off iCloud Keychain sync —
        // matches the existing `kSecAttrSynchronizable=false`.
        dict[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }
}
