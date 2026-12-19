import Foundation
import XCTest
@testable import WiltedMac

/// Direct tests of the cross-process JSON file guard: refusal of symlinks,
/// permissive modes and oversized files, owner-only writes, and link safety
/// of both the data file and the lock, each in an isolated synthetic
/// temporary directory.
@MainActor
final class WiltedLockedFileTests: XCTestCase {
    private let maximumBytes = 1_024
    private let fileName = "guarded.json"
    private let lockName = "guarded.lock"

    private func makeFile() -> WiltedLockedFile {
        WiltedLockedFile(
            directory: wiltedTemporaryDirectory("locked-file"),
            fileName: fileName, lockName: lockName, maximumBytes: maximumBytes
        )
    }

    /// Writes a plain fixture file the guard did not create, with the exact
    /// mode the test names.
    private func seedFile(
        _ file: WiltedLockedFile, payload: Data, posixPermissions: Int
    ) throws {
        try payload.write(to: file.fileURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: posixPermissions], ofItemAtPath: file.fileURL.path
        )
    }

    private func assertRefused(
        _ expression: () throws -> Void, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual($0 as? WiltedLockedFileError, .unsafeFile, file: file, line: line)
        }
    }

    func testExistsSafelyAndReadRefuseASymlinkedFile() throws {
        let file = makeFile()
        let target = file.directory.appendingPathComponent("elsewhere.json")
        try Data("not the ledger".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file.fileURL, withDestinationURL: target)

        assertRefused { _ = try file.existsSafely() }
        assertRefused { _ = try file.read() }
    }

    func testReadRefusesFilesThatAreNotOwnerOnly() throws {
        for mode in [0o644, 0o660, 0o600 + 0o1, 0o400, 0o000] {
            let file = makeFile()
            try seedFile(file, payload: Data("{}".utf8), posixPermissions: mode)
            assertRefused { _ = try file.read() }
        }
    }

    func testReadRefusesAnOversizedFileWhileExistsSafelyAcceptsItsShape() throws {
        let file = makeFile()
        try seedFile(
            file,
            payload: Data(repeating: 0x7b, count: maximumBytes + 1),
            posixPermissions: 0o600
        )

        XCTAssertTrue(try file.existsSafely(), "an oversized file is still a private regular file")
        XCTAssertThrowsError(try file.read()) {
            XCTAssertEqual($0 as? WiltedLockedFileError, .oversized)
        }
    }

    func testWriteRefusesOversizedDataWithoutTouchingTheStoredFile() throws {
        let file = makeFile()
        let stored = Data("{\"kept\":true}".utf8)
        try seedFile(file, payload: stored, posixPermissions: 0o600)

        XCTAssertThrowsError(try file.write(Data(repeating: 0x20, count: maximumBytes + 1))) {
            XCTAssertEqual($0 as? WiltedLockedFileError, .oversized)
        }
        XCTAssertEqual(try file.read(), stored, "the refused write changed nothing")
    }

    func testWriteCreatesAnOwnerOnlyFileAndRoundTripsUnderTheLock() throws {
        let file = makeFile()
        let payload = Data("{\"window\":1}".utf8)

        let readBack = try file.withLock { () -> Data? in
            try file.write(payload)
            return try file.read()
        }

        XCTAssertEqual(readBack, payload)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try file.existsSafely(), true)
    }

    func testWriteReplacesASymlinkInsteadOfFollowingIt() throws {
        let file = makeFile()
        let outside = file.directory.appendingPathComponent("outside.json")
        let original = Data("target bytes".utf8)
        try original.write(to: outside)
        try FileManager.default.createSymbolicLink(at: file.fileURL, withDestinationURL: outside)

        let payload = Data("{\"window\":2}".utf8)
        try file.withLock { try file.write(payload) }

        let attributes = try FileManager.default.attributesOfItem(atPath: file.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try file.read(), payload, "the ledger path now holds the written record")
        XCTAssertEqual(
            try Data(contentsOf: outside), original,
            "the atomic replace never wrote through the link to the target"
        )
    }

    func testWithLockRefusesASymlinkedLockFileInsteadOfFollowingIt() throws {
        let file = makeFile()
        let elsewhere = file.directory.appendingPathComponent("elsewhere.lock")
        try Data("lock target".utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(
            at: file.directory.appendingPathComponent(lockName), withDestinationURL: elsewhere
        )

        XCTAssertThrowsError(try file.withLock { try file.write(Data("{}".utf8)) }) { error in
            XCTAssertEqual(
                error as? WiltedLockedFileError, .lockUnavailable,
                "a symlinked lock fails closed: \(error)"
            )
        }
        XCTAssertEqual(
            try Data(contentsOf: elsewhere), Data("lock target".utf8),
            "the lock was never followed into the target"
        )
    }
}
