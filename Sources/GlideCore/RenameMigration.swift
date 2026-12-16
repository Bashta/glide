import Foundation

/// What to carry over from the app's old name (Freefall) to its new one (Glide). Pure: the app target
/// reads the old preferences, Keychain items and folders, asks these functions what to copy or move, and
/// does the copying (`LegacyDataMigration`). Nothing old is ever deleted, and nothing new is overwritten.
public enum RenameMigration {
    /// The old bundle id, which is also the old preferences domain.
    public static let oldDefaultsDomain = "app.freefall.mac"
    /// The old Keychain service of the API keys.
    public static let oldKeychainService = "app.freefall.mac"
    /// The old and new folder names under ~/Library/Application Support.
    public static let oldSupportFolder = "Freefall"
    public static let newSupportFolder = "Glide"

    /// Set in the new preferences once the preferences and the folder have been migrated.
    public static let defaultsDoneKey = "migration.renamedFromFreefall.defaults"
    /// Set in the new preferences once the Keychain items have been migrated (or the user declined).
    public static let keychainDoneKey = "migration.renamedFromFreefall.keychain"

    /// The old preferences to copy: every key the new domain doesn't have yet, except the migration's own
    /// flags. A value the user already set under the new name always wins.
    public static func defaultsToCopy(old: [String: Any], new: [String: Any]) -> [String: Any] {
        var copy: [String: Any] = [:]
        for (key, value) in old where new[key] == nil && !migrationKeys.contains(key) {
            copy[key] = value
        }
        return copy
    }

    /// The Keychain accounts (provider ids) to copy: those under the old service with no item under the
    /// new one, each once, in a stable order.
    public static func accountsToCopy(old: [String], existingNew: Set<String>) -> [String] {
        var seen = Set<String>()
        return old.filter { !$0.isEmpty && !existingNew.contains($0) && seen.insert($0).inserted }.sorted()
    }

    public enum FolderAction: Equatable, Sendable {
        /// Move the old folder to the new location.
        case move
        /// Both folders exist (a `swift run` build or an earlier launch already created the new one): move
        /// only the old items the new folder lacks (`itemsToMove`), leaving the rest of the old folder alone.
        case mergeMissing
        /// Leave everything where it is: there is no old folder.
        case none
    }

    /// The old Application Support folder moves whole when the new one doesn't exist yet; when both exist,
    /// only the old items missing from the new one move, so nothing under the new name is overwritten.
    public static func folderAction(oldExists: Bool, newExists: Bool) -> FolderAction {
        guard oldExists else { return .none }
        return newExists ? .mergeMissing : .move
    }

    /// The top-level items of the old folder to move into an existing new one: those it doesn't have yet,
    /// in a stable order. Hidden files (.DS_Store) stay behind.
    public static func itemsToMove(old: [String], existingNew: Set<String>) -> [String] {
        Set(old.filter { !$0.isEmpty && !$0.hasPrefix(".") && !existingNew.contains($0) }).sorted()
    }

    /// How a Keychain step ended, and whether it should be tried again at the next launch.
    public enum KeychainOutcome: Equatable, Sendable {
        /// Done: every item was copied or already present (or there were none).
        case finished
        /// The user declined access to the old items: don't ask again.
        case declined
        /// Couldn't read the old items now (keychain locked, interaction not allowed…): try next launch.
        case retryLater
    }

    /// Whether the Keychain migration is over: everything but `retryLater` records the flag.
    public static func recordsKeychainDone(_ outcome: KeychainOutcome) -> Bool {
        outcome != .retryLater
    }

    private static let migrationKeys: Set<String> = [defaultsDoneKey, keychainDoneKey]
}
