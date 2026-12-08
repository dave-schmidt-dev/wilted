import XCTest
import WiltedDomain
@testable import WiltedLibrary

final class LibraryShowPlaybackSpeedTests: XCTestCase {
    func testInvalidRateIsRejectedOnDecode() {
        let bad = Data(#"{"feedID":"f","speed":1.1,"revision":1}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(LibraryShowPlaybackSpeed.self, from: bad))
        let negative = Data(#"{"feedID":"f","speed":1.5,"revision":-1}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(LibraryShowPlaybackSpeed.self, from: negative))
    }

    func testValidSpeedAndResetRoundTrip() throws {
        let feed = try ItemID(rawValue: "f")
        for speed in [Double?.some(1.5), nil] {
            let value = try LibraryShowPlaybackSpeed(feedID: feed, speed: speed, revision: 3)
            let decoded = try JSONDecoder().decode(LibraryShowPlaybackSpeed.self, from: JSONEncoder().encode(value))
            XCTAssertEqual(decoded, value)
        }
    }

    func testStatsWithOneBadSpeedAndOneBadOffsetKeepTheGoodEntries() throws {
        let json = #"""
        {"audioProcessedSeconds":1,"speechGeneratedSeconds":2,"confirmedAdTimeRemovedSeconds":3,
         "fasterPlaybackTimeSavedSeconds":4,
         "showStartOffsets":{"a":{"feedID":"a","seconds":30,"revision":1},"b":{"feedID":"b","seconds":9999,"revision":1}},
         "showPlaybackSpeeds":{"a":{"feedID":"a","speed":1.5,"revision":1},"b":{"feedID":"b","speed":1.1,"revision":1},
                               "c":{"feedID":"other","speed":1.5,"revision":1}}}
        """#
        let stats = try JSONDecoder().decode(LibraryStats.self, from: Data(json.utf8))
        XCTAssertEqual(stats.audioProcessedSeconds, 1)
        XCTAssertEqual(stats.showStartOffsets?.keys.sorted(), ["a"])
        XCTAssertEqual(stats.showPlaybackSpeeds?.keys.sorted(), ["a"])
    }

    func testLossyMapKeepsDroppedEntriesVerbatimOnEncode() throws {
        let json = #"{"a":{"feedID":"a","speed":1.5,"revision":1},"b":{"feedID":"b","speed":1.1,"revision":7,"extra":[1,"x",null,true]}}"#
        let map = try JSONDecoder().decode(LibraryLossyKeyedMap<LibraryShowPlaybackSpeed>.self, from: Data(json.utf8))
        XCTAssertEqual(map.values.keys.sorted(), ["a"])
        XCTAssertEqual(map.rawEntries.keys.sorted(), ["b"])
        let again = try JSONDecoder().decode(LibraryLossyKeyedMap<LibraryShowPlaybackSpeed>.self, from: JSONEncoder().encode(map))
        XCTAssertEqual(again, map)
    }

    func testRawJSONKeepsNumbersBeyondInt64ExactAndNumbersAreNeverBools() throws {
        let decoder = JSONDecoder()
        let big = try decoder.decode(LibraryRawJSON.self, from: Data("18446744073709551615".utf8))
        XCTAssertEqual(big, .unsigned(UInt64.max))
        let encoded = try JSONEncoder().encode(big)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "18446744073709551615")
        XCTAssertEqual(try decoder.decode(LibraryRawJSON.self, from: Data("9223372036854775807".utf8)), .integer(Int64.max))
        XCTAssertEqual(try decoder.decode(LibraryRawJSON.self, from: Data("1.5".utf8)), .number(1.5))
        XCTAssertEqual(try decoder.decode(LibraryRawJSON.self, from: Data("0".utf8)), .integer(0))
        XCTAssertEqual(try decoder.decode(LibraryRawJSON.self, from: Data("1".utf8)), .integer(1))
        XCTAssertEqual(try decoder.decode(LibraryRawJSON.self, from: Data("true".utf8)), .bool(true))
        XCTAssertEqual(try decoder.decode(LibraryRawJSON.self, from: Data("false".utf8)), .bool(false))
        let nested = Data(#"{"big":[18446744073709551615,0,1,true]}"#.utf8)
        let value = try decoder.decode(LibraryRawJSON.self, from: nested)
        XCTAssertEqual(value, .object(["big": .array([.unsigned(UInt64.max), .integer(0), .integer(1), .bool(true)])]))
    }
}
