import XCTest
@testable import GlideCore

final class RenameMigrationTests: XCTestCase {

    func testCopiesOnlyKeysTheNewDomainLacks() {
        let old: [String: Any] = ["model": "haiku", "effort": "high", "speakReplies": true]
        let new: [String: Any] = ["effort": "low"]
        let copy = RenameMigration.defaultsToCopy(old: old, new: new)
        XCTAssertEqual(Set(copy.keys), ["model", "speakReplies"])
        XCTAssertEqual(copy["model"] as? String, "haiku")
        XCTAssertEqual(copy["speakReplies"] as? Bool, true)
    }

    func testNewValuesAlwaysWin() {
        let copy = RenameMigration.defaultsToCopy(old: ["model": "sonnet"], new: ["model": "haiku"])
        XCTAssertTrue(copy.isEmpty)
    }

    func testEmptyOldDomainCopiesNothing() {
        XCTAssertTrue(RenameMigration.defaultsToCopy(old: [:], new: ["model": "haiku"]).isEmpty)
    }

    func testMigrationFlagsAreNeverCopied() {
        let old: [String: Any] = [RenameMigration.defaultsDoneKey: true, RenameMigration.keychainDoneKey: true, "model": "haiku"]
        XCTAssertEqual(Set(RenameMigration.defaultsToCopy(old: old, new: [:]).keys), ["model"])
    }

    func testCopyingTwiceIsANoOp() {
        let old: [String: Any] = ["model": "haiku", "providerBaseURLs": ["ollama": "http://localhost:11434"]]
        var new: [String: Any] = [:]
        for (key, value) in RenameMigration.defaultsToCopy(old: old, new: new) { new[key] = value }
        XCTAssertTrue(RenameMigration.defaultsToCopy(old: old, new: new).isEmpty)
        XCTAssertEqual(new["providerBaseURLs"] as? [String: String], ["ollama": "http://localhost:11434"])
    }

    func testAccountsToCopySkipsExistingEmptyAndDuplicates() {
        let accounts = RenameMigration.accountsToCopy(old: ["openrouter", "minimax", "", "minimax", "deepseek"],
                                                      existingNew: ["deepseek"])
        XCTAssertEqual(accounts, ["minimax", "openrouter"])
    }

    func testAccountsToCopyWhenEverythingExists() {
        XCTAssertTrue(RenameMigration.accountsToCopy(old: ["minimax"], existingNew: ["minimax"]).isEmpty)
    }

    func testFolderMovesOnlyWhenTheNewOneIsMissing() {
        XCTAssertEqual(RenameMigration.folderAction(oldExists: true, newExists: false), .move)
        XCTAssertEqual(RenameMigration.folderAction(oldExists: true, newExists: true), .mergeMissing)
        XCTAssertEqual(RenameMigration.folderAction(oldExists: false, newExists: false), .none)
        XCTAssertEqual(RenameMigration.folderAction(oldExists: false, newExists: true), .none)
    }

    func testMergeMovesOnlyItemsTheNewFolderLacks() {
        let items = RenameMigration.itemsToMove(old: ["workspace", "AppNotes.json", "OpenCode", ".DS_Store", ""],
                                                existingNew: ["workspace"])
        XCTAssertEqual(items, ["AppNotes.json", "OpenCode"])
        XCTAssertTrue(RenameMigration.itemsToMove(old: ["workspace"], existingNew: ["workspace"]).isEmpty)
    }

    func testKeychainFlagIsRecordedUnlessRetrying() {
        XCTAssertTrue(RenameMigration.recordsKeychainDone(.finished))
        XCTAssertTrue(RenameMigration.recordsKeychainDone(.declined))
        XCTAssertFalse(RenameMigration.recordsKeychainDone(.retryLater))
    }

    func testOldIdentifiers() {
        XCTAssertEqual(RenameMigration.oldDefaultsDomain, "app.freefall.mac")
        XCTAssertEqual(RenameMigration.oldKeychainService, "app.freefall.mac")
        XCTAssertEqual(RenameMigration.oldSupportFolder, "Freefall")
        XCTAssertEqual(RenameMigration.newSupportFolder, "Glide")
    }
}
