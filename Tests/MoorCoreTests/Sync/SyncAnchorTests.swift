import XCTest
@testable import MoorCore

final class SyncAnchorTests: XCTestCase {
    func testRoundTrip() throws {
        for sequence: Int64 in [0, 1, 255, 256, 1 << 40, Int64.max] {
            let anchor = SyncAnchor(epoch: UUID(), sequence: sequence)
            XCTAssertEqual(try SyncAnchor(decoding: anchor.encoded), anchor)
        }
    }

    func testEncodingIsStable() {
        let epoch = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
        let encoded = SyncAnchor(epoch: epoch, sequence: 258).encoded
        let expected: [UInt8] = [1,
            0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
            0, 0, 0, 0, 0, 0, 1, 2]
        XCTAssertEqual([UInt8](encoded), expected)
    }

    func testGarbageThrows() {
        let valid = SyncAnchor(epoch: UUID(), sequence: 5).encoded
        var wrongVersion = valid
        wrongVersion[0] = 9
        var negative = valid
        negative[17] = 0xFF
        let cases: [Data] = [
            Data(),
            Data([1]),
            Data("not an anchor".utf8),
            valid.dropLast(),
            valid + Data([0]),
            wrongVersion,
            negative,
            Data(repeating: 0xFF, count: 25),
        ]
        for data in cases {
            XCTAssertThrowsError(try SyncAnchor(decoding: data), "\(data as NSData)")
        }
    }

    func testDecodingSlicedDataWithNonZeroStartIndex() throws {
        let anchor = SyncAnchor(epoch: UUID(), sequence: 77)
        let padded = Data([9, 9, 9]) + anchor.encoded
        XCTAssertEqual(try SyncAnchor(decoding: padded.dropFirst(3)), anchor)
    }
}
