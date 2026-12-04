import AppKit
import SwiftUI
import XCTest
@testable import WiltedMac
import WiltedDomain
import WiltedProducer

extension WiltedPixelSnapshotTests {
    /// One case per way the record-mode helper decides whether to rewrite a baseline. A failing case names itself.
    func testSnapshotBaselinePreservesExistingBytesWhenMatchingInRecordMode() throws {
        func png(_ bitmap: NSBitmapImageRep) throws -> Data {
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }

        // Matching bytes in record mode are left alone.
        do {
            let label = "matching baseline"
            let baseline = try baselineTestURL(for: "matching-baseline")
            let existingBytes = try png(makeSolidBitmap(width: 4, height: 2, red: 17, green: 34, blue: 51, alpha: 255))
            try existingBytes.write(to: baseline, options: .atomic)
            let actualBitmap = makeSolidBitmap(width: 4, height: 2, red: 17, green: 34, blue: 51, alpha: 255)
            let mutation = try applySnapshotRecordModeUpdate(
                baseline: baseline, actual: actualBitmap, actualPNG: try png(actualBitmap), forceRecord: false)
            XCTAssertFalse(mutation, label)
            XCTAssertEqual(try Data(contentsOf: baseline), existingBytes, label)
        } catch {
            XCTFail("matching baseline: \(error)")
        }

        // A missing, unreadable, differently sized or materially different baseline is replaced.
        let replacement = makeSolidBitmap(width: 3, height: 2, red: 12, green: 25, blue: 38, alpha: 255)
        let staleBaselines: [(label: String, name: String, size: (Int, Int, UInt8, UInt8, UInt8)?, raw: String?)] = [
            ("missing baseline", "missing-baseline", nil, nil),
            ("unreadable baseline", "unreadable-baseline", nil, "not-an-image"),
            ("dimension mismatch baseline", "dimension-mismatch-baseline", (2, 2, 12, 25, 38), nil),
            ("material mismatch baseline", "material-mismatch-baseline", (3, 2, 1, 2, 3), nil),
        ]
        for stale in staleBaselines {
            do {
                let replacementBytes = try png(replacement)
                let baseline = try baselineTestURL(for: stale.name)
                if let raw = stale.raw {
                    try Data(raw.utf8).write(to: baseline, options: .atomic)
                } else if let size = stale.size {
                    let old = makeSolidBitmap(width: size.0, height: size.1, red: size.2, green: size.3, blue: size.4, alpha: 255)
                    try png(old).write(to: baseline, options: .atomic)
                }
                let mutation = try applySnapshotRecordModeUpdate(
                    baseline: baseline, actual: replacement, actualPNG: replacementBytes, forceRecord: false)
                XCTAssertTrue(mutation, stale.label)
                if stale.size == nil, stale.raw == nil {
                    XCTAssertTrue(FileManager.default.fileExists(atPath: baseline.path), stale.label)
                }
            } catch {
                XCTFail("\(stale.label): \(error)")
            }
        }

        // Force-record rewrites a matching-size baseline; without record mode it changes nothing.
        let forceCases: [(label: String, name: String, recordMode: Bool, expectsRewrite: Bool)] = [
            ("force record enabled", "force-record-baseline", true, true),
            ("force record without record mode", "force-without-record", false, false),
        ]
        for forceCase in forceCases {
            do {
                let baseline = try baselineTestURL(for: forceCase.name)
                let existingBytes = try png(makeSolidBitmap(width: 2, height: 2, red: 12, green: 25, blue: 38, alpha: 255))
                try existingBytes.write(to: baseline, options: .atomic)
                let actualBitmap = makeSolidBitmap(width: 2, height: 2, red: 13, green: 26, blue: 39, alpha: 255)
                let actualBytes = try png(actualBitmap)
                let mutation = try applySnapshotRecordModeUpdate(
                    baseline: baseline, actual: actualBitmap, actualPNG: actualBytes,
                    forceRecord: true, recordMode: forceCase.recordMode)
                XCTAssertEqual(mutation, forceCase.expectsRewrite, forceCase.label)
                if forceCase.expectsRewrite {
                    XCTAssertNotEqual(try Data(contentsOf: baseline), existingBytes, forceCase.label)
                } else {
                    XCTAssertEqual(try Data(contentsOf: baseline), existingBytes, forceCase.label)
                }
            } catch {
                XCTFail("\(forceCase.label): \(error)")
            }
        }
    }
}
