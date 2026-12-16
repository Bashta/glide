import Foundation
import GlideCore
import os
import Security

/// Carries the user's data over from the app's old name, Freefall, at launch, before any setting or key
/// is read: preferences (old domain `app.freefall.mac`), API keys (old Keychain service `app.freefall.mac`)
/// and ~/Library/Application Support/Freefall. One-time and idempotent: it only adds what is missing under
/// the new name, never overwrites, and never deletes the old data. Key values are never logged.
///
/// `RenameMigration` (GlideCore) decides what to copy; this type does the reading and writing.
enum LegacyDataMigration {
    private static let log = Logger(subsystem: "app.glide", category: "migration")

    /// Runs the steps that haven't finished yet. Only the bundled app migrates (`swift run` has no bundle id
    /// and keeps its own preferences), and `touchKeychain: false` skips the Keychain step for debug modes
    /// that must never show a Keychain prompt.
    static func runIfNeeded(defaults: UserDefaults = .standard, touchKeychain: Bool = true) {
        guard Bundle.main.bundleIdentifier != nil,
              Bundle.main.bundleIdentifier != RenameMigration.oldDefaultsDomain else { return }

        if !defaults.bool(forKey: RenameMigration.defaultsDoneKey) {
            migrateDefaults(into: defaults)
            migrateSupportFolder()
            defaults.set(true, forKey: RenameMigration.defaultsDoneKey)
        }
        if touchKeychain, !defaults.bool(forKey: RenameMigration.keychainDoneKey) {
            let outcome = migrateKeychain()
            if RenameMigration.recordsKeychainDone(outcome) {
                defaults.set(true, forKey: RenameMigration.keychainDoneKey)
            }
        }
    }

    // MARK: Preferences

    private static func migrateDefaults(into defaults: UserDefaults) {
        guard let old = defaults.persistentDomain(forName: RenameMigration.oldDefaultsDomain), !old.isEmpty else { return }
        let new = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
        let copy = RenameMigration.defaultsToCopy(old: old, new: new)
        for (key, value) in copy { defaults.set(value, forKey: key) }
        log.info("Copied \(copy.count, privacy: .public) preferences from the old domain")
    }

    // MARK: Application Support

    private static func migrateSupportFolder() {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let old = support.appendingPathComponent(RenameMigration.oldSupportFolder, isDirectory: true)
        let new = support.appendingPathComponent(RenameMigration.newSupportFolder, isDirectory: true)
        let action = RenameMigration.folderAction(oldExists: fm.fileExists(atPath: old.path),
                                                  newExists: fm.fileExists(atPath: new.path))
        switch action {
        case .none:
            return
        case .move:
            do {
                try fm.moveItem(at: old, to: new)
                log.info("Moved the Application Support folder to its new name")
            } catch {
                log.error("Couldn't move the Application Support folder: \(error.localizedDescription, privacy: .public)")
            }
        case .mergeMissing:
            // The new folder already exists (e.g. `swift run` created its workspace): bring over only what it
            // lacks, such as AppNotes.json, and never replace an item that is already there.
            let oldItems = (try? fm.contentsOfDirectory(atPath: old.path)) ?? []
            let newItems = Set((try? fm.contentsOfDirectory(atPath: new.path)) ?? [])
            var moved = 0
            for name in RenameMigration.itemsToMove(old: oldItems, existingNew: newItems) {
                do {
                    try fm.moveItem(at: old.appendingPathComponent(name), to: new.appendingPathComponent(name))
                    moved += 1
                } catch {
                    log.error("Couldn't move an Application Support item: \(error.localizedDescription, privacy: .public)")
                }
            }
            log.info("Moved \(moved, privacy: .public) Application Support items to the new folder")
        }
    }

    // MARK: Keychain

    private static func migrateKeychain() -> RenameMigration.KeychainOutcome {
        // Attributes only: listing the old items never asks the user for access.
        var listQuery = baseQuery(service: RenameMigration.oldKeychainService)
        listQuery[kSecMatchLimit as String] = kSecMatchLimitAll
        listQuery[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let listStatus = SecItemCopyMatching(listQuery as CFDictionary, &result)
        switch listStatus {
        case errSecSuccess: break
        case errSecItemNotFound: return .finished
        case errSecUserCanceled, errSecAuthFailed: return .declined
        default:
            log.error("Couldn't list the old Keychain items: \(listStatus, privacy: .public)")
            return .retryLater
        }
        let items = (result as? [[String: Any]]) ?? []
        let oldAccounts = items.compactMap { $0[kSecAttrAccount as String] as? String }
        let existing = Set(oldAccounts.filter { KeychainStore.exists(account: $0) })
        let accounts = RenameMigration.accountsToCopy(old: oldAccounts, existingNew: existing)

        var outcome = RenameMigration.KeychainOutcome.finished
        var copied = 0
        for account in accounts {
            // Reading the value of an item another app created may show one Keychain prompt per item.
            var readQuery = baseQuery(service: RenameMigration.oldKeychainService)
            readQuery[kSecAttrAccount as String] = account
            readQuery[kSecReturnData as String] = true
            readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            var data: CFTypeRef?
            let status = SecItemCopyMatching(readQuery as CFDictionary, &data)
            switch status {
            case errSecSuccess:
                guard let value = data as? Data, !value.isEmpty else { continue }
                if add(value, account: account) { copied += 1 } else { outcome = .retryLater }
            case errSecItemNotFound:
                continue
            case errSecUserCanceled, errSecAuthFailed:
                // The user said no: don't ask for the remaining items, now or at the next launch.
                log.info("Copied \(copied, privacy: .public) API keys; the user declined access to the rest")
                return .declined
            default:
                log.error("Couldn't read an old Keychain item: \(status, privacy: .public)")
                outcome = .retryLater
            }
        }
        log.info("Copied \(copied, privacy: .public) API keys from the old Keychain service")
        return outcome
    }

    /// Adds the item under the new service, leaving any existing one alone.
    private static func add(_ value: Data, account: String) -> Bool {
        var item = baseQuery(service: KeychainStore.service)
        item[kSecAttrAccount as String] = account
        item[kSecValueData as String] = value
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(item as CFDictionary, nil)
        return status == errSecSuccess || status == errSecDuplicateItem
    }

    private static func baseQuery(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
