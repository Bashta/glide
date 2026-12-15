import Combine
import Foundation

/// API keys for the API model providers (one per `ModelPreset` id: "minimax", "openrouter", …), kept in the macOS Keychain and
/// cached in memory after the first read so turns never wait on the Keychain. Values are never logged.
@MainActor
final class APIKeyStore: ObservableObject {
    static let shared = APIKeyStore()

    /// Bumped on every change, so views and the app can react.
    @Published private(set) var revision = 0
    /// Values read successfully (or "" when the Keychain has no item). A failed read is never cached.
    private var cache: [String: String] = [:]
    /// Whether the Keychain has an item, for providers whose value hasn't been read yet.
    private var existence: [String: Bool] = [:]
    /// When reading a provider's key last failed (access denied, keychain locked…). Retried after
    /// `readRetryInterval`, so a denied prompt isn't shown again on every request of one turn.
    private var readFailures: [String: ContinuousClock.Instant] = [:]
    private let readRetryInterval: Duration = .seconds(5)

    /// False only in debug modes that must never touch the Keychain (`--panel-snapshot`): keys then come
    /// from the environment override alone.
    var usesKeychain = true

    /// Whether `FREEFALL_<PRESET>_API_KEY` replaces the Keychain key. Only in debug builds (`swift run`,
    /// where the debug modes live and every rebuild would otherwise ask for Keychain access again): a
    /// release build ignores the variable, so a value set with `launchctl setenv` or inherited from a
    /// shell can never quietly send real tasks to someone else's account.
    #if DEBUG
    static let allowsEnvironmentOverride = true
    #else
    static let allowsEnvironmentOverride = false
    #endif

    /// The environment variable that overrides a provider's key: FREEFALL_<PRESET ID>_API_KEY with the id
    /// uppercased and "-" turned into "_", e.g. FREEFALL_OPENROUTER_API_KEY, FREEFALL_CUSTOM_OPENAI_API_KEY.
    nonisolated static func environmentVariable(for presetID: String) -> String {
        "FREEFALL_\(presetID.uppercased().replacingOccurrences(of: "-", with: "_"))_API_KEY"
    }

    /// The value of the environment override, whether or not this build lets it replace the Keychain key.
    /// The debug modes use it alone when `--base-url` sends the key to a server the user named. Never written anywhere.
    func environmentKey(for presetID: String) -> String? {
        let name = Self.environmentVariable(for: presetID)
        let value = ProcessInfo.processInfo.environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    /// The environment override, when this build honours it.
    private func overrideKey(for presetID: String) -> String? {
        Self.allowsEnvironmentOverride ? environmentKey(for: presetID) : nil
    }

    func key(for presetID: String) -> String {
        if let env = overrideKey(for: presetID) { return env }
        if let cached = cache[presetID] { return cached }
        guard usesKeychain else { return "" }
        if let failed = readFailures[presetID], failed.duration(to: .now) < readRetryInterval { return "" }
        switch KeychainStore.readValue(account: presetID) {
        case let .found(value):
            readFailures[presetID] = nil
            cache[presetID] = value
            return value
        case .notFound:
            readFailures[presetID] = nil
            cache[presetID] = ""
            existence[presetID] = false
            return ""
        case .failed:
            // Not cached: the key is still in the Keychain, and a later request asks again.
            readFailures[presetID] = .now
            return ""
        }
    }

    /// Whether a key is available. Doesn't read the value from the Keychain (no access prompt): menus
    /// and setup checks call this for every provider; the value is read when a request needs it.
    func hasKey(for presetID: String) -> Bool {
        if overrideKey(for: presetID) != nil { return true }
        if let cached = cache[presetID] { return !cached.isEmpty }
        guard usesKeychain else { return false }
        if let known = existence[presetID] { return known }
        let found = KeychainStore.exists(account: presetID)
        existence[presetID] = found
        return found
    }

    /// Whether the last attempt to read a saved key failed (access denied, keychain locked…), so the
    /// UI can say so instead of asking for a key the Keychain still holds.
    func keychainReadFailed(for presetID: String) -> Bool {
        overrideKey(for: presetID) == nil && cache[presetID] == nil && readFailures[presetID] != nil
    }

    /// Whether the key comes from the environment override (Settings can't change or remove it then).
    func keyIsFromEnvironment(for presetID: String) -> Bool { overrideKey(for: presetID) != nil }

    /// Saves (or, when empty, removes) the key. Returns false if the Keychain refused.
    @discardableResult
    func setKey(_ value: String, for presetID: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard usesKeychain else { return false }
        let ok = trimmed.isEmpty
            ? KeychainStore.delete(account: presetID) || KeychainStore.readValue(account: presetID) == .notFound
            : KeychainStore.save(trimmed, account: presetID)
        if ok {
            cache[presetID] = trimmed
            existence[presetID] = !trimmed.isEmpty
            readFailures[presetID] = nil
        }
        revision += 1
        return ok
    }
}
