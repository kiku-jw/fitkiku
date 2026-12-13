// SPDX-License-Identifier: MPL-2.0

import Foundation
import Security

enum SecureStoreError: LocalizedError {
    case keychain(OSStatus)
    case invalidStoredValue

    var errorDescription: String? {
        switch self {
        case .keychain:
            String(localized: "Secure storage is unavailable on this device. FitKiku cannot connect until it is available.")
        case .invalidStoredValue:
            String(localized: "Secure storage could not be read. Disconnect and connect FitKiku again.")
        }
    }
}

struct KeychainStore: Sendable {
    struct ConnectionMetadata: Codable {
        let serverAddress: String
        let timezoneIdentifier: String
    }

    private let service: String
    private let credentialAccount = "healthkit-device-credential"
    private let installationAccount = "healthkit-installation-id"
    private let privateShareURLAccount = "healthkit-private-share-url"

    init(service: String = "com.kikuai.fitkiku.health") {
        self.service = service
    }

    func installationID() throws -> String {
        if let existing = try load(account: installationAccount) {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        try save(created, account: installationAccount)
        return created
    }

    func credential() throws -> String? {
        try load(account: credentialAccount)
    }

    func connection() throws -> (credential: String, metadata: ConnectionMetadata?)? {
        let request = query(account: credentialAccount).merging([
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { _, new in new }
        guard let result = try copyMatching(request) else { return nil }
        guard let attributes = result as? [String: Any],
              let data = attributes[kSecValueData as String] as? Data,
              let credential = String(data: data, encoding: .utf8)
        else { throw SecureStoreError.invalidStoredValue }

        // Older items contain only the credential in kSecValueData.
        guard let metadata = attributes[kSecAttrGeneric as String] as? Data, !metadata.isEmpty else {
            return (credential, nil)
        }
        guard let connection = try? JSONDecoder().decode(ConnectionMetadata.self, from: metadata) else {
            throw SecureStoreError.invalidStoredValue
        }
        return (credential, connection)
    }

    func saveCredential(_ credential: String, metadata: ConnectionMetadata? = nil) throws {
        let data = try metadata.map { try JSONEncoder().encode($0) } ?? Data()
        try save(credential, account: credentialAccount, generic: data)
    }

    func deleteCredential() throws {
        let status = SecItemDelete(query(account: credentialAccount) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecureStoreError.keychain(status)
        }
    }

    func privateShareURL() throws -> URL? {
        guard let value = try load(account: privateShareURLAccount) else { return nil }
        guard let url = URL(string: value) else { throw SecureStoreError.invalidStoredValue }
        return url
    }

    func savePrivateShareURL(_ url: URL) throws {
        try save(url.absoluteString, account: privateShareURLAccount)
    }

    func deletePrivateShareURL() throws {
        let status = SecItemDelete(query(account: privateShareURLAccount) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecureStoreError.keychain(status)
        }
    }

    private func save(_ value: String, account: String, generic: Data? = nil) throws {
        guard let data = value.data(using: .utf8) else {
            throw SecureStoreError.invalidStoredValue
        }
        var attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if let generic { attributes[kSecAttrGeneric as String] = generic }
        let updateStatus = SecItemUpdate(
            query(account: account) as CFDictionary,
            attributes as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw SecureStoreError.keychain(updateStatus)
        }
        let item = query(account: account).merging(attributes) { _, new in new }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw SecureStoreError.keychain(status)
        }
    }

    private func load(account: String) throws -> String? {
        let request = query(account: account).merging([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { _, new in new }
        guard let result = try copyMatching(request) else { return nil }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw SecureStoreError.invalidStoredValue
        }
        return value
    }

    private func copyMatching(_ request: [String: Any]) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SecureStoreError.keychain(status)
        }
        guard let result else { throw SecureStoreError.invalidStoredValue }
        return result
    }

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

actor SyncStateStore {
    private let defaults: UserDefaults
    private let storageKey: String

    init(defaults: UserDefaults = .standard, storageKey: String = "healthkit.confirmed-days") {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    init(suiteName: String, storageKey: String = "healthkit.confirmed-days") {
        defaults = UserDefaults(suiteName: suiteName)!
        self.storageKey = storageKey
    }

    func state(for localDate: String) -> ConfirmedDayState? {
        loadAll()[localDate]
    }

    func confirm(_ state: ConfirmedDayState, for localDate: String) throws {
        var states = loadAll()
        states[localDate] = state
        defaults.set(try CanonicalJSON.encoder().encode(states), forKey: storageKey)
    }

    func clear() {
        defaults.removeObject(forKey: storageKey)
    }

    private func loadAll() -> [String: ConfirmedDayState] {
        guard let data = defaults.data(forKey: storageKey) else { return [:] }
        return (try? CanonicalJSON.decoder().decode([String: ConfirmedDayState].self, from: data)) ?? [:]
    }
}

final class DeferredObserverSyncStore: @unchecked Sendable {
    private let lock = NSLock()
    private let defaults: UserDefaults
    private let storageKey: String
    // In-memory ordering only; persistent storage remains a health-free boolean.
    private var revision: UInt64 = 0

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "healthkit.deferred-observer-sync"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    func isPending() -> Bool {
        lock.withLock { defaults.bool(forKey: storageKey) }
    }

    func pendingRevision() -> UInt64? {
        lock.withLock { defaults.bool(forKey: storageKey) ? revision : nil }
    }

    @discardableResult
    func markPending() -> UInt64 {
        lock.withLock {
            revision &+= 1
            defaults.set(true, forKey: storageKey)
            return revision
        }
    }

    func clear(ifUnchangedSince expectedRevision: UInt64) {
        lock.withLock {
            guard revision == expectedRevision else { return }
            defaults.removeObject(forKey: storageKey)
        }
    }

    func clear() {
        lock.withLock {
            revision &+= 1
            defaults.removeObject(forKey: storageKey)
        }
    }
}

actor ProtectedOutbox {
    private let directory: URL

    init(directory: URL? = nil) throws {
        if let directory {
            self.directory = directory
        } else {
            let root = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
            self.directory = root.appendingPathComponent("FitKikuHealthOutbox", isDirectory: true)
        }
        try FileManager.default.createDirectory(
            at: self.directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = self.directory
        try mutableDirectory.setResourceValues(values)
    }

    func pending(for localDate: String) throws -> PendingDay? {
        let file = fileURL(for: localDate)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try CanonicalJSON.decoder().decode(PendingDay.self, from: Data(contentsOf: file))
    }

    func save(_ pending: PendingDay) throws {
        let data = try CanonicalJSON.encoder().encode(pending)
        try data.write(
            to: fileURL(for: pending.summary.localDate),
            options: [.atomic, .completeFileProtection]
        )
    }

    func remove(localDate: String) throws {
        let file = fileURL(for: localDate)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    func clear() throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        for file in files where file.pathExtension == "json" {
            try FileManager.default.removeItem(at: file)
        }
    }

    private func fileURL(for localDate: String) -> URL {
        let safeName = localDate.filter { $0.isNumber || $0 == "-" }
        return directory.appendingPathComponent("\(safeName).json", isDirectory: false)
    }
}
