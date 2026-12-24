import XCTest
@testable import UrosCore

final class SupportFolderTests: XCTestCase {
    private var parent: URL!

    override func setUpWithError() throws {
        parent = FileManager.default.temporaryDirectory.appending(path: "SupportFolderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: parent)
    }

    private func write(_ text: String, to path: String) throws {
        let url = parent.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testTheLibraryFromPocketScribeMovesToUros() throws {
        try write("[]", to: "PocketScribe/voices.json")
        try write("item", to: "PocketScribe/Library/a.json")
        let base = SupportFolder.prepare(in: parent)
        XCTAssertEqual(base.lastPathComponent, "Uros")
        XCTAssertEqual(try String(contentsOf: base.appending(path: "Library/a.json"), encoding: .utf8), "item")
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appending(path: "voices.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appending(path: "PocketScribe").path))
    }

    func testAnExistingUrosFolderIsLeftAlone() throws {
        try write("new", to: "Uros/Library/b.json")
        try write("old", to: "PocketScribe/Library/a.json")
        let base = SupportFolder.prepare(in: parent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appending(path: "Library/b.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appending(path: "Library/a.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: parent.appending(path: "PocketScribe").path), "nothing deleted")
    }

    func testTheLibraryFromHushpadMovesToUros() throws {
        try write("hush", to: "Hushpad/Library/h.json")
        try write("scribe", to: "PocketScribe/Library/s.json")
        let base = SupportFolder.prepare(in: parent)
        XCTAssertEqual(base.lastPathComponent, "Uros")
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appending(path: "Library/h.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appending(path: "Hushpad").path))
    }

    func testNewestOldNameWins() throws {
        try write("pad", to: "PocketPad/Library/p.json")
        try write("scribe", to: "PocketScribe/Library/s.json")
        let base = SupportFolder.prepare(in: parent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appending(path: "Library/s.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appending(path: "Audio").path))
    }

    func testOldSettingsAreCopiedOnceWithoutOverwriting() throws {
        let suite = "SupportFolderTests.\(UUID().uuidString)"
        let oldDomain = "SupportFolderTests.old.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            defaults.removePersistentDomain(forName: oldDomain)
        }
        defaults.setPersistentDomain(["serverModel": "gemma3:12b", "engineKind": "localServer"], forName: oldDomain)
        defaults.set("apple", forKey: "engineKind")
        SupportFolder.copyOldSettings(from: oldDomain, into: defaults)
        XCTAssertEqual(defaults.string(forKey: "serverModel"), "gemma3:12b")
        XCTAssertEqual(defaults.string(forKey: "engineKind"), "apple", "a setting already made here wins")
        defaults.removeObject(forKey: "serverModel")
        SupportFolder.copyOldSettings(from: oldDomain, into: defaults)
        XCTAssertNil(defaults.string(forKey: "serverModel"), "copied only once")
    }
}
