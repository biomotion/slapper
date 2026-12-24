// LidAngleReportTests.swift — las report decoding, table-driven from bytes measured on this Mac
// (measured with probe-kit/lid) plus malformed and out-of-range variants.
import Foundation
import Testing
import SlapHardware

struct LidDecodeCase: CustomTestStringConvertible, Sendable {
    let name: String
    let bytes: [UInt8]
    let length: Int
    let expected: Double?
    var testDescription: String { name }
}

/// Report 7 (Feature/Input ID 7, 0.01°).
private let fineCases: [LidDecodeCase] = [
    LidDecodeCase(name: "measured [07 ac 2c 00 00] len 5 = 114.36°", bytes: [0x07, 0xAC, 0x2C, 0x00, 0x00], length: 5, expected: 114.36),
    LidDecodeCase(name: "measured [07 af 2c 00 00] (verify rerun) = 114.39°", bytes: [0x07, 0xAF, 0x2C, 0x00, 0x00], length: 5, expected: 114.39),
    LidDecodeCase(name: "8-byte buffer pre-filled 0xEE: bytes past len are ignored", bytes: [0x07, 0xAC, 0x2C, 0x00, 0x00, 0xEE, 0xEE, 0xEE], length: 5, expected: 114.36),
    LidDecodeCase(name: "shortest valid report, len 3", bytes: [0x07, 0xAC, 0x2C], length: 3, expected: 114.36),
    LidDecodeCase(name: "closed lid 0.00°", bytes: [0x07, 0x00, 0x00, 0x00, 0x00], length: 5, expected: 0),
    LidDecodeCase(name: "nearly closed 0.10°", bytes: [0x07, 0x0A, 0x00, 0x00, 0x00], length: 5, expected: 0.10),
    LidDecodeCase(name: "upper bound 360.00° (36000)", bytes: [0x07, 0xA0, 0x8C, 0x00, 0x00], length: 5, expected: 360),
    LidDecodeCase(name: "36001 is outside 0...360", bytes: [0x07, 0xA1, 0x8C, 0x00, 0x00], length: 5, expected: nil),
    LidDecodeCase(name: "all-ones payload is implausible", bytes: [0x07, 0xFF, 0xFF, 0xFF, 0xFF], length: 5, expected: nil),
    LidDecodeCase(name: "nonzero byte above the 32-bit value is implausible", bytes: [0x07, 0xAC, 0x2C, 0x00, 0x00, 0x01], length: 6, expected: nil),
    LidDecodeCase(name: "length 2 is too short", bytes: [0x07, 0xAC, 0x2C, 0x00, 0x00], length: 2, expected: nil),
    LidDecodeCase(name: "length 1 is too short", bytes: [0x07], length: 1, expected: nil),
    LidDecodeCase(name: "length 0", bytes: [], length: 0, expected: nil),
    LidDecodeCase(name: "length beyond the bytes is malformed", bytes: [0x07, 0xAC, 0x2C], length: 5, expected: nil),
    LidDecodeCase(name: "wrong ID: report 1 bytes", bytes: [0x01, 0x72, 0x00], length: 3, expected: nil),
    LidDecodeCase(name: "wrong ID: measured report 3 [03 5b 70 45 01 00]", bytes: [0x03, 0x5B, 0x70, 0x45, 0x01, 0x00], length: 6, expected: nil),
    LidDecodeCase(name: "wrong ID: zeroed buffer", bytes: [0, 0, 0, 0, 0, 0, 0, 0], length: 5, expected: nil),
]

/// Report 1 (Feature/Input ID 1, whole degrees).
private let coarseCases: [LidDecodeCase] = [
    LidDecodeCase(name: "measured [01 72 00] len 3 = 114°", bytes: [0x01, 0x72, 0x00], length: 3, expected: 114),
    LidDecodeCase(name: "8-byte buffer pre-filled 0xEE", bytes: [0x01, 0x72, 0x00, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE], length: 3, expected: 114),
    LidDecodeCase(name: "closed 0°", bytes: [0x01, 0x00, 0x00], length: 3, expected: 0),
    LidDecodeCase(name: "high byte used: [01 2c 01] = 300°", bytes: [0x01, 0x2C, 0x01], length: 3, expected: 300),
    LidDecodeCase(name: "upper bound 360°", bytes: [0x01, 0x68, 0x01], length: 3, expected: 360),
    LidDecodeCase(name: "361° is outside 0...360", bytes: [0x01, 0x69, 0x01], length: 3, expected: nil),
    LidDecodeCase(name: "0xFFFF is implausible", bytes: [0x01, 0xFF, 0xFF], length: 3, expected: nil),
    LidDecodeCase(name: "length 2 is too short", bytes: [0x01, 0x72, 0x00], length: 2, expected: nil),
    LidDecodeCase(name: "length beyond the bytes is malformed", bytes: [0x01, 0x72], length: 3, expected: nil),
    LidDecodeCase(name: "wrong ID: report 7 bytes", bytes: [0x07, 0xAC, 0x2C, 0x00, 0x00], length: 5, expected: nil),
    LidDecodeCase(name: "wrong ID: measured report 4 [04 02]+pad", bytes: [0x04, 0x02, 0x00], length: 3, expected: nil),
]

@Suite("las report decoding")
struct LidAngleReportTests {
    @Test("report 7 (0.01°)", arguments: fineCases)
    func fine(_ c: LidDecodeCase) {
        let got = LidAngleReport.decodeFine(c.bytes, length: c.length)
        if let want = c.expected {
            #expect(got.map { abs($0 - want) < 1e-9 } == true, "got \(String(describing: got)), want \(want)")
        } else {
            #expect(got == nil)
        }
    }

    @Test("report 1 (whole degrees)", arguments: coarseCases)
    func coarse(_ c: LidDecodeCase) {
        let got = LidAngleReport.decodeCoarse(c.bytes, length: c.length)
        #expect(got == c.expected)
    }

    @Test("report 1 is the floor of report 7 for the same reading (114 vs 114.36 / 114.39)")
    func coarseIsFloorOfFine() throws {
        let f1 = try #require(LidAngleReport.decodeFine([0x07, 0xAC, 0x2C, 0x00, 0x00], length: 5))
        let f2 = try #require(LidAngleReport.decodeFine([0x07, 0xAF, 0x2C, 0x00, 0x00], length: 5))
        let c = try #require(LidAngleReport.decodeCoarse([0x01, 0x72, 0x00], length: 3))
        #expect(c == f1.rounded(.down) && c == f2.rounded(.down))
    }

    @Test("every centidegree value of the descriptor range decodes exactly (0...36000)")
    func fullRange() {
        var mismatches = 0
        for v in stride(from: 0, through: 36000, by: 1) {
            let b: [UInt8] = [0x07, UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), 0, 0]
            if LidAngleReport.decodeFine(b, length: 5) != Double(v) / 100 { mismatches += 1 }
        }
        #expect(mismatches == 0)
    }

    @Test("constants: verified match keys, report IDs, 8-byte GetReport buffer")
    func constants() {
        #expect(LidAngleReport.vendorID == 0x05AC && LidAngleReport.productID == 0x8104)
        #expect(LidAngleReport.usagePage == 0x20 && LidAngleReport.usage == 0x8A)
        #expect(LidAngleReport.fineReportID == 7 && LidAngleReport.coarseReportID == 1)
        #expect(LidAngleReport.bufferSize == 8)
        #expect(LidAngleReport.plausibleRange == 0...360)
    }
}
