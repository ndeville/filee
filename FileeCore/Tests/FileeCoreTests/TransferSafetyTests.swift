import XCTest
@testable import FileeCore

/// Every file and symlink is synthetic, under a fresh temporary root.
final class TransferSafetyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var fixtureName: String!
    private var trash = Set<String>()

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("filee-safety-" + UUID().uuidString)
        fixtureName = root.lastPathComponent + ".txt"
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        // Only the exact Trash paths returned for our unique fixture files.
        for path in trash { try? fm.removeItem(atPath: path) }
        try? fm.removeItem(at: root)
    }

    private func p(_ name: String) -> String { root.appendingPathComponent(name).path }
    private func write(_ rel: String, _ value: String) throws {
        let url = root.appendingPathComponent(rel)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
    }
    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    private func track(_ record: UndoRecord) {
        switch record {
        case .trashed(let pairs): for p in pairs where p.from.hasPrefix(root.path + "/") && !p.to.isEmpty { trash.insert(p.to) }
        case .group(let records): for r in records { track(r) }
        default: break
        }
    }
    private func fixture() throws -> (source: String, target: String, folder: String) {
        try write("src/" + fixtureName, "NEW")
        try write("dst/" + fixtureName, "OLD")
        return (p("src/" + fixtureName), p("dst/" + fixtureName), p("dst"))
    }
    private func assertNoStaging(in folder: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: folder).contains { $0.hasPrefix(".filee-copy-") }, file: file, line: line)
    }

    func testExclusiveCopyAndMovePreserveExistingDestination() throws {
        let f = try fixture()
        XCTAssertThrowsError(try FileOps.copyItem(f.source, to: f.target))
        XCTAssertEqual(read(f.source), "NEW")
        XCTAssertEqual(read(f.target), "OLD")
        XCTAssertThrowsError(try FileOps.moveItem(f.source, to: f.target))
        XCTAssertEqual(read(f.source), "NEW")
        XCTAssertEqual(read(f.target), "OLD")
        try assertNoStaging(in: f.folder)
    }

    func testExistingDanglingSymlinkIsNotOverwritten() throws {
        try write("source.txt", "NEW")
        try fm.createSymbolicLink(atPath: p("link.txt"), withDestinationPath: p("missing"))
        XCTAssertThrowsError(try FileOps.copyItem(p("source.txt"), to: p("link.txt")))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: p("link.txt")), p("missing"))
        XCTAssertEqual(FileOps.uniqueName("link.txt", in: root.path), "link 2.txt")
        try assertNoStaging(in: root.path)
    }

    func testAliasedSameFolderCopyDuplicatesAndMoveIsNoOp() throws {
        try write("actual/" + fixtureName, "ORIGINAL")
        try fm.createSymbolicLink(atPath: p("alias"), withDestinationPath: p("actual"))
        let source = p("actual/" + fixtureName)
        let t = Transfer(mode: .copy, sources: [source], into: p("alias"))
        t.resolveConflict = { _ in XCTFail("same item must not offer Replace"); return (.replace, false) }
        _ = t.run()
        XCTAssertTrue(t.errors.isEmpty, "\(t.errors)")
        XCTAssertEqual(read(source), "ORIGINAL")
        XCTAssertEqual(t.results.count, 1)
        if let duplicate = t.results.first { XCTAssertEqual(read(duplicate), "ORIGINAL") }
        let move = Transfer(mode: .move, sources: [source], into: p("alias"))
        move.resolveConflict = { _ in XCTFail("same item must not offer Replace"); return (.replace, false) }
        XCTAssertNil(move.run())
        XCTAssertEqual(read(source), "ORIGINAL")
        try assertNoStaging(in: p("actual"))
    }

    func testDirectoryCannotBeCopiedIntoAliasedDescendant() throws {
        try write("tree/sub/value.txt", "ORIGINAL")
        try fm.createSymbolicLink(atPath: p("alias"), withDestinationPath: p("tree/sub"))
        XCTAssertThrowsError(try FileOps.copyItem(p("tree"), to: p("alias/tree")))
        let t = Transfer(mode: .copy, sources: [p("tree")], into: p("alias"))
        XCTAssertNil(t.run())
        XCTAssertFalse(t.errors.isEmpty)
        XCTAssertEqual(read(p("tree/sub/value.txt")), "ORIGINAL")
        try assertNoStaging(in: p("tree/sub"))
    }

    func testReplaceCopyUndoAndRedoRestoresBothVersions() throws {
        let f = try fixture()
        let t = Transfer(mode: .copy, sources: [f.source], into: f.folder)
        t.resolveConflict = { _ in (.replace, false) }
        let record = try XCTUnwrap(t.run()); track(record)
        XCTAssertEqual(t.errors, [])
        XCTAssertEqual(read(f.target), "NEW")
        let redo = try record.revert(); track(redo)
        XCTAssertEqual(read(f.target), "OLD")
        XCTAssertEqual(read(f.source), "NEW")
        let undo = try redo.revert(); track(undo)
        XCTAssertEqual(read(f.target), "NEW")
        XCTAssertEqual(read(f.source), "NEW")
        try assertNoStaging(in: f.folder)
    }

    func testReplaceMoveUndoAndRedoRestoresBothVersions() throws {
        let f = try fixture()
        let t = Transfer(mode: .move, sources: [f.source], into: f.folder)
        t.resolveConflict = { _ in (.replace, false) }
        let record = try XCTUnwrap(t.run()); track(record)
        XCTAssertEqual(t.errors, [])
        XCTAssertNil(read(f.source))
        XCTAssertEqual(read(f.target), "NEW")
        let redo = try record.revert(); track(redo)
        XCTAssertEqual(read(f.target), "OLD")
        XCTAssertEqual(read(f.source), "NEW")
        let undo = try redo.revert(); track(undo)
        XCTAssertEqual(read(f.target), "NEW")
        XCTAssertNil(read(f.source))
    }

    func testFailedReplaceRestoresOriginal() throws {
        let f = try fixture()
        let t = Transfer(mode: .copy, sources: [f.source], into: f.folder)
        t.resolveConflict = { _ in
            // Simulate a concurrent deletion before transfer, in the test fixture only.
            try? self.fm.removeItem(atPath: f.source)
            return (.replace, false)
        }
        XCTAssertNil(t.run())
        XCTAssertFalse(t.errors.isEmpty)
        XCTAssertEqual(read(f.target), "OLD")
        try assertNoStaging(in: f.folder)
    }

    func testCancelledReplaceDoesNotTouchOriginal() throws {
        let f = try fixture()
        let t = Transfer(mode: .copy, sources: [f.source], into: f.folder)
        t.resolveConflict = { _ in t.cancel.cancel(); return (.replace, false) }
        XCTAssertNil(t.run())
        XCTAssertEqual(read(f.target), "OLD")
        XCTAssertEqual(read(f.source), "NEW")
        try assertNoStaging(in: f.folder)
    }

    func testChangedDestinationDuringConflictIsNotTrashed() throws {
        let f = try fixture()
        let t = Transfer(mode: .copy, sources: [f.source], into: f.folder)
        t.resolveConflict = { _ in
            do {
                try self.fm.moveItem(atPath: f.target, toPath: self.p("dst/backup"))
                try self.write("dst/" + self.fixtureName, "OTHER")
            } catch { XCTFail("fixture update: \(error)") }
            return (.replace, false)
        }
        XCTAssertNil(t.run())
        XCTAssertFalse(t.errors.isEmpty)
        XCTAssertEqual(read(f.target), "OTHER")
        XCTAssertEqual(read(p("dst/backup")), "OLD")
        XCTAssertEqual(read(f.source), "NEW")
    }

    func testCaseOnlyRenameCanBeUndone() throws {
        try write("lower.txt", "CASE")
        let renamed = try FileOps.rename(p("lower.txt"), to: "LOWER.txt")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["LOWER.txt"])
        _ = try UndoRecord.moved([.init(p("lower.txt"), renamed)]).revert()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["lower.txt"])
        XCTAssertEqual(read(p("lower.txt")), "CASE")
    }
}
