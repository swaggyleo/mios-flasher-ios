import XCTest
@testable import MiOSFlasherCore

private final class StorageChannel: RpcChannel {
    let label = "UDP fixture"
    var sent = [[UInt8]]()
    var status: UInt8 = 0
    var corrupt = false
    var orphanBytes = 640
    var moreForever = false
    func close() {}
    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        sent.append(packet)
        var r = Array(packet.prefix(24))
        r[5] |= 128
        r[7] = status
        if status != 0 { return r }
        if packet[5] == 48 {
            let clean = packet[6] == 1
            r[6] = clean ? 2 : 3
            r.replaceSubrange(12..<16, with: LE.u32(clean ? orphanBytes : 0))
            r[16] = 24
            for n in [12000000, 4500000, 7500000, 2300000, clean ? 0 : orphanBytes] {
                r.append(contentsOf: LE.u32(n))
            }
            r.append(contentsOf: [0, 16, 8, clean ? 0 : 2])
        } else if packet[5] == 49 {
            let first = packet.u32le(at: 12) == 0
            r[6] = first || moreForever ? 1 : 0
            r.replaceSubrange(12..<16, with: LE.u32(1))
            r[16] = 72
            r.append(contentsOf: LE.u32(3500))
            r.append(contentsOf: [first ? 1 : 0, 3, 0, 0])
            r.append(contentsOf: (first || moreForever ? "原厂" : "file.cfg").utf8)
            r += [UInt8](repeating: 0, count: 96 - r.count)
        }
        } else if packet[5] == 64 || packet[5] == 65 {
            let cap = packet[5] == 65 ? Int(packet.u32le(at: 12)) : 570
            r.replaceSubrange(16..<20, with: LE.u32(32))
            r.append(contentsOf: LE.u16(cap))                 // +0 capacityDah
            r.append(cap > 0 ? 2 : 0)                         // +2 state
            r.append(0x1E)                                    // +3 flags (temp+volt+curr+charging)
            r.append(contentsOf: LE.u16(4600))                // +4 qEff01mAh (460.0)
            r.append(contentsOf: LE.u16(542))                 // +6 cEffDah (54.2)
            r.append(contentsOf: LE.u16(1180))                // +8 fullRangeDkm (118.0)
            r.append(contentsOf: LE.u16(825))                 // +10 dispRangeDkm (82.5)
            r.append(contentsOf: LE.u16(830))                 // +12 targetRangeDkm (83.0)
            r.append(contentsOf: LE.u16(760))                 // +14 stockRangeDkm (76.0)
            r.append(contentsOf: LE.u16(645))                 // +16 learnedMaturityDkm (64.5)
            r.append(contentsOf: LE.u16(Int(UInt16(bitPattern: -5)))) // +18 ambientTempC (-5°C)
            r.append(contentsOf: LE.u32(1284))                // +20 lifetimeKm
            r.append(contentsOf: LE.u16(5350))                // +24 liveVoltCv (53.50 V)
            r.append(20)                                      // +26 reservePctX4 (5.00%)
            r.append(85)                                      // +27 coldWeightPct (85%)
            r.append(contentsOf: LE.u32(7))                   // +28 seq
        }
        if corrupt { r.removeLast() }
        return r
    }
}

final class StorageTests: XCTestCase {
    func testStatsAndConfirmedCleanup() throws {
        let ch = StorageChannel()
        let client = MthClient(channel: ch)
        let s = try client.storageInfo()
        XCTAssertEqual(ch.sent.map { $0[6] }, [0])
        XCTAssertEqual(s.totalBytes, 12000000)
        XCTAssertEqual(s.freeBytes, 4500000)
        XCTAssertEqual(s.usedBytes, 7500000)
        XCTAssertEqual(s.miosBytes, 2300000)
        XCTAssertEqual(s.blockSize, 4096)
        XCTAssertEqual(s.orphanFiles, 2)
        XCTAssertEqual(s.reclaimedFiles, 0)
        let cleaned = try client.cleanOrphans(expected: s)
        XCTAssertEqual(ch.sent.map { $0[6] }, [0, 0, 1])
        XCTAssertTrue(ch.sent.allSatisfy { $0[5] == 48 && $0.count == 24 })
        XCTAssertEqual(cleaned.reclaimedFiles, 2)
        XCTAssertEqual(cleaned.reclaimedBytes, 640)
        XCTAssertThrowsError(try client.cleanOrphans(expected: cleaned))
    }

    func testChangedSnapshotAndOldFirmware() throws {
        let ch = StorageChannel()
        let client = MthClient(channel: ch)
        let s = try client.storageInfo()
        ch.orphanBytes += 1
        XCTAssertThrowsError(try client.cleanOrphans(expected: s))
        ch.status = 1
        XCTAssertThrowsError(try client.storageInfo())
        XCTAssertTrue(ch.sent.allSatisfy { $0[6] == 0 })
    }

    func testReadOnlyPagination() throws {
        let ch = StorageChannel()
        let client = MthClient(channel: ch)
        let items = try client.dataDirectory(["res"])
        XCTAssertEqual(items.map { $0.name }, ["原厂", "file.cfg"])
        XCTAssertTrue(items[0].isDirectory)
        XCTAssertEqual(items[1].size, 3500)
        XCTAssertEqual(ch.sent.map { $0.u32le(at: 12) }, [0, 1])
        XCTAssertTrue(ch.sent.allSatisfy {
            $0[5] == 49 && $0[6] == 0 && $0.u32le(at: 16) == 4 &&
            Array($0.dropFirst(24)) == Array("/data/res\0".utf8)
        })
        XCTAssertThrowsError(try client.dataDirectory([".."]))
        XCTAssertThrowsError(try client.dataDirectory(["a/b"]))
        XCTAssertEqual(ch.sent.count, 2)
    }

    func testTruncatedResponsesAndRepeatedPage() {
        let ch = StorageChannel()
        let client = MthClient(channel: ch)
        ch.corrupt = true
        XCTAssertThrowsError(try client.storageInfo())
        XCTAssertThrowsError(try client.dataDirectory([]))
        ch.corrupt = false
        ch.moreForever = true
        XCTAssertThrowsError(try client.dataDirectory([]))
    }

    func testSmartRangeQueryAndConfigure() throws {
        let ch = StorageChannel()
        let client = MthClient(channel: ch)

        let status = try XCTUnwrap(try client.smartRangeStatus())
        XCTAssertEqual(status.capacityDah, 570)
        XCTAssertEqual(status.state, 2)
        XCTAssertTrue(status.isEnabled)
        XCTAssertFalse(status.isProxyPv)
        XCTAssertTrue(status.isTempValid)
        XCTAssertTrue(status.isLiveVoltOk)
        XCTAssertTrue(status.isLiveCurrOk)
        XCTAssertTrue(status.isCharging)
        XCTAssertEqual(status.qEff01mAh, 4600)
        XCTAssertEqual(status.cEffDah, 542)
        XCTAssertEqual(status.fullRangeDkm, 1180)
        XCTAssertEqual(status.dispRangeDkm, 825)
        XCTAssertEqual(status.targetRangeDkm, 830)
        XCTAssertEqual(status.stockRangeDkm, 760)
        XCTAssertEqual(status.learnedMaturityDkm, 645)
        XCTAssertEqual(status.ambientTempC, -5)
        XCTAssertEqual(status.lifetimeKm, 1284)
        XCTAssertEqual(status.liveVoltCv, 5350)
        XCTAssertEqual(status.reservePctX4, 20)
        XCTAssertEqual(status.coldWeightPct, 85)
        XCTAssertEqual(status.seq, 7)

        let updated = try client.configureSmartRange(capacityDah: 1200, resetLearning: true)
        XCTAssertEqual(updated.capacityDah, 1200)
        XCTAssertEqual(ch.sent.last?[5], 65)
        XCTAssertEqual(ch.sent.last?[6], 1)
        XCTAssertEqual(ch.sent.last?.u32le(at: 12), 1200)

        let disabled = try client.configureSmartRange(capacityDah: 0, resetLearning: false)
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertEqual(ch.sent.last?[6], 0)
        XCTAssertEqual(ch.sent.last?.u32le(at: 12), 0)

        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 99))
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 2501))

        ch.status = 1
        XCTAssertNil(try client.smartRangeStatus())
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 570))
    }
}
