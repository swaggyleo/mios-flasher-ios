import Foundation

/// TFT Wi-Fi firmware OTA over TCP 16868 (IAP commands 7…10, ack 11).
public final class TftOtaSession {
    public struct Progress {
        public let percent: Int
        public let packetIndex: Int
        public let totalPackets: Int
        public let bytesPerSecond: Double
        public let sentBytes: Int
        public let totalBytes: Int
        public let elapsedSeconds: TimeInterval
        public let retryCount: Int
        public let batchAck: Int

        public init(percent: Int,
                    packetIndex: Int,
                    totalPackets: Int,
                    bytesPerSecond: Double,
                    sentBytes: Int = 0,
                    totalBytes: Int = 0,
                    elapsedSeconds: TimeInterval = 0,
                    retryCount: Int = 0,
                    batchAck: Int = 1) {
            self.percent = percent
            self.packetIndex = packetIndex
            self.totalPackets = totalPackets
            self.bytesPerSecond = bytesPerSecond
            self.sentBytes = sentBytes
            self.totalBytes = totalBytes
            self.elapsedSeconds = elapsedSeconds
            self.retryCount = retryCount
            self.batchAck = batchAck
        }
    }

    public static let chunkSize = 128
    public static let maxConsecutiveRetransmits = 10
    public static let maxTotalRetransmits = 30
    private let link: OtaLink
    private let firmware: [UInt8]
    private let packageInfo: FirmwareValidator.PackageInfo
    private var rxBuffer = [UInt8]()

    public init(link: OtaLink, firmware: [UInt8], packageInfo: FirmwareValidator.PackageInfo) {
        self.link = link
        self.firmware = firmware
        self.packageInfo = packageInfo
    }

    /// Returns `true` when the dashboard accepted BEGIN/WRITE/CRC/RESET.
    @discardableResult
    public func run(stage: @escaping (String) -> Void,
                    progress: @escaping (Progress) -> Void,
                    isCancelled: () -> Bool = { false }) throws -> Bool {
        let md5 = packageInfo.md5
        var beginPayload = LE.u32(firmware.count)
        beginPayload.append(contentsOf: md5)

        stage(String(format: "TCP 已连接，发送 BEGIN (size=%d B, MD5=%@...)", firmware.count, Hex.encode(Array(md5[0..<6]))))
        try link.write(try NinebotFrame.buildIap(dst: NinebotFrame.boardTft, cmd: NinebotFrame.IapCmd.begin.rawValue, index: 0, payload: beginPayload))
        try link.flush()

        let beginAck = try readAck(timeout: 15, stage: "TFT Wi-Fi BEGIN")
        try requireStatusZero(beginAck, stage: "TFT Wi-Fi BEGIN")

        var responsePackCount = 1
        var resumeIndex = -1
        if beginAck.payload.count >= 3 {
            let reported = beginAck.payload.u16le(at: 1)
            if reported > 0 { responsePackCount = reported }
            if beginAck.payload.count >= 7 && (beginAck.payload[6] & 0x80) == 0 {
                resumeIndex = Int(beginAck.payload.i32le(at: 3))
            }
        }

        let totalPackets = (firmware.count + TftOtaSession.chunkSize - 1) / TftOtaSession.chunkSize
        var packetIndex = resumeIndex < 0 ? 0 : resumeIndex + 1
        guard packetIndex >= 0 && packetIndex <= totalPackets else {
            throw NinebotError.rejected("TFT 断点索引异常: \(resumeIndex)/\(totalPackets)")
        }
        stage(String(format: "BEGIN 握手成功 (batchAck=%d, resume=%d, 共 %d 包)，开始高速传输...",
                     responsePackCount, resumeIndex, totalPackets))

        let startIndex = packetIndex
        let startTime = Date()
        var rateStartIndex = packetIndex
        var rateStartTime = startTime
        var maxPercent = Swift.min(99, packetIndex * 100 / Swift.max(1, totalPackets))
        var retryCount = 0
        var totalRetries = 0
        var lastPercent = -1
        var lastReport = Date.distantPast

        let initialSentBytes = Swift.min(firmware.count, packetIndex * TftOtaSession.chunkSize)
        progress(Progress(percent: maxPercent,
                          packetIndex: packetIndex,
                          totalPackets: totalPackets,
                          bytesPerSecond: 0,
                          sentBytes: initialSentBytes,
                          totalBytes: firmware.count,
                          elapsedSeconds: 0,
                          retryCount: 0,
                          batchAck: responsePackCount))

        while packetIndex < totalPackets {
            if isCancelled() { throw NinebotError.transport("用户取消了刷机") }
            let offset = packetIndex * TftOtaSession.chunkSize
            let length = Swift.min(TftOtaSession.chunkSize, firmware.count - offset)
            let chunk = Array(firmware[offset..<(offset + length)])
            let indexField = responsePackCount > 0 ? packetIndex % responsePackCount : 0
            let needAck = responsePackCount <= 1
                || (packetIndex + 1) % responsePackCount == 0
                || packetIndex == totalPackets - 1

            try link.write(try NinebotFrame.buildIap(dst: NinebotFrame.boardTft,
                                                     cmd: NinebotFrame.IapCmd.write.rawValue,
                                                     index: UInt8(indexField & 0xFF),
                                                     payload: chunk))
            if needAck {
                try link.flush()
                let ack = try readAck(timeout: 15, stage: "TFT Wi-Fi WRITE #\(packetIndex)")
                if ack.index == 11 {
                    throw NinebotError.rejected("TFT Wi-Fi WRITE 被车机拒绝, status=11 (packet=\(packetIndex))" + NinebotFrame.statusHint(11) + "。已立即停止，未发送 CRC/RESET；请保持通电并重新确认后再试（支持断点续传）")
                }
                if ack.index == 5 || ack.index == 3 || ack.index == 4 {
                    totalRetries += 1
                    let failPercent = packetIndex * 100 / Swift.max(1, totalPackets)
                    if totalRetries > TftOtaSession.maxTotalRetransmits {
                        throw NinebotError.rejected("车机请求重传超过累计上限 (\(TftOtaSession.maxTotalRetransmits) 次，status=\(ack.index)，packet=\(packetIndex)/\(totalPackets)，约 \(failPercent)%)，已中止且未发送 CRC/RESET。建议检查 /data 剩余空间并重连热点后断点续传")
                    }
                    if retryCount >= TftOtaSession.maxConsecutiveRetransmits {
                        throw NinebotError.rejected("车机连续重传超过上限 (\(TftOtaSession.maxConsecutiveRetransmits) 次，status=\(ack.index)，packet=\(packetIndex)/\(totalPackets)，约 \(failPercent)%)，已中止且未发送 CRC/RESET。建议检查 /data 剩余空间并重连热点后断点续传")
                    }
                    retryCount += 1
                    let reported = ack.payload.count >= 4 ? Int(ack.payload.i32le(at: 0)) : Int.min
                    let batchStart = Swift.max(0, packetIndex - Swift.max(1, responsePackCount) + 1)
                    let acked = (reported >= -1 && reported < packetIndex) ? reported : batchStart - 1
                    let next = Swift.max(0, acked + 1)
                    if ack.index != 5 {
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                    stage(String(format: "车机请求重传 status=%d (连续 %d/%d，累计 %d/%d): 回退至第 %d 包 (acked=%d)",
                                 ack.index, retryCount, TftOtaSession.maxConsecutiveRetransmits,
                                 totalRetries, TftOtaSession.maxTotalRetransmits, next, acked))
                    packetIndex = next
                    rateStartIndex = next
                    rateStartTime = Date()
                    let rollbackSentBytes = Swift.min(firmware.count, next * TftOtaSession.chunkSize)
                    progress(Progress(percent: maxPercent,
                                      packetIndex: next,
                                      totalPackets: totalPackets,
                                      bytesPerSecond: 0,
                                      sentBytes: rollbackSentBytes,
                                      totalBytes: firmware.count,
                                      elapsedSeconds: Swift.max(0.1, Date().timeIntervalSince(startTime)),
                                      retryCount: totalRetries,
                                      batchAck: responsePackCount))
                    continue
                }
                if ack.index != 0 {
                    throw NinebotError.rejected("TFT Wi-Fi WRITE 被拒绝, status=\(ack.index) (packet=\(packetIndex))" + NinebotFrame.statusHint(ack.index))
                }
                retryCount = 0
            }

            packetIndex += 1
            let now = Date()
            let rawPercent = Swift.min(99, packetIndex * 100 / Swift.max(1, totalPackets))
            let percent = Swift.max(maxPercent, rawPercent)
            maxPercent = percent
            if percent != lastPercent || now.timeIntervalSince(lastReport) >= 0.2 || packetIndex == totalPackets {
                let elapsed = Swift.max(0.1, now.timeIntervalSince(startTime))
                let rateElapsed = Swift.max(0.1, now.timeIntervalSince(rateStartTime))
                let deltaBytes = Double(Swift.max(0, packetIndex - rateStartIndex)) * Double(TftOtaSession.chunkSize)
                let sentBytes = Swift.min(firmware.count, packetIndex * TftOtaSession.chunkSize)
                progress(Progress(percent: percent,
                                  packetIndex: packetIndex,
                                  totalPackets: totalPackets,
                                  bytesPerSecond: deltaBytes / rateElapsed,
                                  sentBytes: sentBytes,
                                  totalBytes: firmware.count,
                                  elapsedSeconds: elapsed,
                                  retryCount: totalRetries,
                                  batchAck: responsePackCount))
                lastPercent = percent
                lastReport = now
            }
        }

        try link.flush()
        let crc = NinebotFrame.iapCrc(firmware)
        stage(String(format: "%.2f MB 传输完成，正在等待车机校验 MD5 与 CRC (0x%08X)...",
                     Double(firmware.count) / 1_048_576.0, crc))
        try link.write(try NinebotFrame.buildIap(dst: NinebotFrame.boardTft,
                                                 cmd: NinebotFrame.IapCmd.crc.rawValue,
                                                 index: 0,
                                                 payload: LE.u32(crc)))
        try link.flush()
        let crcAck = try readAck(timeout: 35, stage: "TFT Wi-Fi CRC")
        try requireStatusZero(crcAck, stage: "TFT Wi-Fi CRC")

        stage("MD5 与 CRC 双校验通过！正在发送 RESET 指令重启进入 OTA 刷写界面...")
        try link.write(try NinebotFrame.buildIap(dst: NinebotFrame.boardTft,
                                                 cmd: NinebotFrame.IapCmd.reset.rawValue,
                                                 index: 0,
                                                 payload: [0]))
        try link.flush()
        Thread.sleep(forTimeInterval: 0.6)
        let totalElapsed = Swift.max(0.1, Date().timeIntervalSince(startTime))
        let avgRate = Double(firmware.count) / totalElapsed
        progress(Progress(percent: 100,
                          packetIndex: totalPackets,
                          totalPackets: totalPackets,
                          bytesPerSecond: avgRate,
                          sentBytes: firmware.count,
                          totalBytes: firmware.count,
                          elapsedSeconds: totalElapsed,
                          retryCount: totalRetries,
                          batchAck: responsePackCount))
        stage("刷机指令已完成！请保持车辆通电等待仪表进度条写完 4 个分区并自动重启（约 30-60 秒）")
        return true
    }

    // MARK: - framing

    private func readAck(timeout: TimeInterval, stage: String) throws -> NinebotFrame.IapFrame {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let popped = NinebotFrame.popIapFrame(rxBuffer) {
                rxBuffer.removeFirst(popped.consumed)
                if popped.frame.cmd == NinebotFrame.IapCmd.ack.rawValue
                    || (popped.frame.cmd >= NinebotFrame.IapCmd.begin.rawValue && popped.frame.cmd <= NinebotFrame.IapCmd.reset.rawValue) {
                    return popped.frame
                }
                continue
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw NinebotError.timeout("\(stage) 等待车机应答超时 (\(Int(timeout * 1000)) ms)")
            }
            guard let chunk = try link.read(timeout: Swift.min(remaining, 3.0)), !chunk.isEmpty else {
                continue
            }
            rxBuffer.append(contentsOf: chunk)
        }
    }

    private func requireStatusZero(_ frame: NinebotFrame.IapFrame, stage: String) throws {
        guard frame.index != 0 else { return }
        throw NinebotError.rejected("\(stage) 被车机拒绝, status=\(frame.index)" + NinebotFrame.statusHint(frame.index))
    }
}
