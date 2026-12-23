import XCTest
@testable import Luminol

final class GeotagProtocolTests: XCTestCase {
    func testEncodeGPSFixMatchesDCS5Native16B() throws {
        // 2025-12-17 09:46:40 UTC -> unix 1765964800 -> gps_epoch = 1450000000
        let ts = Date(timeIntervalSince1970: Double(GeotagProtocol.gpsEpochUnixOffset + 1_450_000_000))
        let pkt = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(
                latitude: 35.6812362,
                longitude: 139.7671248,
                altitudeMeters: 42.4,
                timestamp: ts
            )
        )
        XCTAssertEqual(pkt.count, 16)
        XCTAssertEqual(readU32LE(pkt, 0), 1_450_000_000)
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 4)), 356_812_362)
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 8)), 1_397_671_248)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pkt, 12)), 42)
        XCTAssertEqual(pkt[14], 0x41) // 'A'
        XCTAssertEqual(pkt[15], 0x00)
    }

    func testEncodeGPSRejectsNullIslandAndOutOfRange() {
        let now = Date()
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 0, longitude: 0, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 91, longitude: 10, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 10, longitude: -181, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: .nan, longitude: 10, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 10, longitude: .infinity, altitudeMeters: 0, timestamp: now))
        XCTAssertNil(GeotagProtocol.encodeGPSFix(latitude: 10, longitude: 10, altitudeMeters: 0, timestamp: Date(timeIntervalSince1970: .nan)))
    }

    func testEncodeGPSNegativeCoordsAndClamping() throws {
        // Southern & Western hemisphere + negative altitude
        let pkt = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(
                latitude: -33.8688197,
                longitude: -151.2092955,
                altitudeMeters: -120.6,
                timestamp: Date.distantPast
            )
        )
        XCTAssertEqual(readU32LE(pkt, 0), 0) // pre-1980 clamped to 0
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 4)), -338_688_197)
        XCTAssertEqual(Int32(bitPattern: readU32LE(pkt, 8)), -1_512_092_955)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pkt, 12)), -121)

        // Altitude clamping & NaN fallback + distantFuture epoch clamping
        let pktHi = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(latitude: 10, longitude: 20, altitudeMeters: 99_999, timestamp: Date.distantFuture)
        )
        XCTAssertEqual(readU32LE(pktHi, 0), GeotagProtocol.gpsEpochMax)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktHi, 12)), 30_000)

        let pktNanAlt = try XCTUnwrap(
            GeotagProtocol.encodeGPSFix(latitude: 10, longitude: 20, altitudeMeters: .nan, timestamp: Date())
        )
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktNanAlt, 12)), 0)
    }

    func testEncodeGPSClear() {
        let pkt = GeotagProtocol.encodeGPSClear()
        XCTAssertEqual(pkt.count, 16)
        for i in 0..<16 {
            XCTAssertEqual(pkt[i], i == 14 ? 0x56 : 0x00)
        }
    }

    func testEncodeTimeSyncUTCAndDST() throws {
        // 2026-07-04 12:34:56 UTC in America/New_York (EDT: standard UTC-5 = -300 min, DST = 1)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 7, day: 4, hour: 12, minute: 34, second: 56)))
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let pkt = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: ny))

        XCTAssertEqual(pkt.count, 10)
        XCTAssertEqual(readU16LE(pkt, 0), 2026)
        XCTAssertEqual(pkt[2], 7)
        XCTAssertEqual(pkt[3], 4)
        XCTAssertEqual(pkt[4], 12)
        XCTAssertEqual(pkt[5], 34)
        XCTAssertEqual(pkt[6], 56)
        XCTAssertEqual(Int16(bitPattern: readU16LE(pkt, 7)), -300)
        XCTAssertEqual(pkt[9], 1)

        // Non-DST standard timezone (Asia/Shanghai = +480, DST = 0)
        let sh = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let pktSH = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: sh))
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktSH, 7)), 480)
        XCTAssertEqual(pktSH[9], 0)

        // Half-hour / 45-min offsets (India +330, Nepal +345)
        let kol = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let pktIN = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: kol))
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktIN, 7)), 330)

        let ktm = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu"))
        let pktNP = try XCTUnwrap(GeotagProtocol.encodeTimeSync(date: date, timeZone: ktm))
        XCTAssertEqual(Int16(bitPattern: readU16LE(pktNP, 7)), 345)

        // Out-of-range years rejected
        let y1999 = try XCTUnwrap(cal.date(from: DateComponents(year: 1999, month: 12, day: 31, hour: 23, minute: 59, second: 59)))
        XCTAssertNil(GeotagProtocol.encodeTimeSync(date: y1999, timeZone: sh))
    }

    func testDecodeCameraStatusAndSlices() throws {
        let raw = Data([0x01, 0x0F, 0x01, 0x05, 0x2A, 0x00, 0x03, 0x00])
        let st = try XCTUnwrap(GeotagProtocol.decodeCameraStatus(raw))
        XCTAssertEqual(st.protoVersion, 1)
        XCTAssertTrue(st.flags.contains(.hasFix))
        XCTAssertTrue(st.flags.contains(.lowPowerActive))
        XCTAssertEqual(st.command, .needFix)
        XCTAssertEqual(st.fixAgeSeconds, 10)
        XCTAssertEqual(st.gpsRxCount, 42)
        XCTAssertEqual(st.clkSyncCount, 3)

        // Non-zero startIndex Data slice + high-byte counters + 0xFF age + unknown cmd
        let padded = Data([0xAA, 0xBB, 0x01, 0x0A, 0x99, 0xFF, 0x34, 0x12, 0x78, 0x56])
        let slice = padded[2..<10]
        XCTAssertEqual(slice.startIndex, 2)
        let st2 = try XCTUnwrap(GeotagProtocol.decodeCameraStatus(slice))
        XCTAssertEqual(st2.protoVersion, 1)
        XCTAssertFalse(st2.flags.contains(.hasFix))
        XCTAssertEqual(st2.command, .info)
        XCTAssertNil(st2.fixAgeSeconds)
        XCTAssertEqual(st2.gpsRxCount, 0x1234)
        XCTAssertEqual(st2.clkSyncCount, 0x5678)

        // Short payload rejected
        XCTAssertNil(GeotagProtocol.decodeCameraStatus(Data([0x01, 0x02, 0x03])))
    }

    func testUUIDParityWithCameraFirmware() {
        XCTAssertEqual(GeotagProtocol.serviceUUID.uuidString, "7C4E0001-5A3B-4D9E-9F1A-6C8D2B4E0001")
        XCTAssertEqual(GeotagProtocol.gpsFixCharUUID.uuidString, "7C4E0002-5A3B-4D9E-9F1A-6C8D2B4E0001")
        XCTAssertEqual(GeotagProtocol.timeSyncCharUUID.uuidString, "7C4E0003-5A3B-4D9E-9F1A-6C8D2B4E0001")
        XCTAssertEqual(GeotagProtocol.camStatusCharUUID.uuidString, "7C4E0004-5A3B-4D9E-9F1A-6C8D2B4E0001")
    }

    private func readU16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readU32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
