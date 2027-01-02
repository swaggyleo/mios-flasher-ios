import Foundation
import SwiftUI
import UIKit
import CoreBluetooth
import Combine
import MiOSFlasherCore

/// Simple thread-safe cancellation flag shared with the worker thread.
final class CancelToken {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }
    func cancel() {
        lock.lock(); flag = true; lock.unlock()
    }
    func reset() {
        lock.lock(); flag = false; lock.unlock()
    }
}

enum FirmwareChoice: String, CaseIterable, Identifiable {
    case mios
    case stock
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mios: return "mios-tft v1.7.1（米系主题）"
        case .stock: return "原厂 2.5.15 回滚包"
        case .custom: return "本地自定义固件"
        }
    }

    var shortTitle: String {
        switch self {
        case .mios: return "米系 v1.7.1"
        case .stock: return "原厂回滚"
        case .custom: return "自定义"
        }
    }
}

struct FirmwareAsset {
    let resourceName: String
    let expectedSize: Int
    let expectedSha256: String
}

enum BuiltinTheme: String, CaseIterable, Identifiable {
    case xiaomi = "xiaomi_os"
    case eva = "eva_system01"
    case bmw = "bmw_id8"
    case ktm = "ktm_track_big"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .xiaomi: return "小米澎湃 OS · 光域"
        case .eva: return "EVA 战术蜂窝"
        case .bmw: return "BMW iDrive 8"
        case .ktm: return "KTM 赛道·大数字"
        }
    }

    var fileLabel: String { "\(title) (\(rawValue).ntm)" }
}

/// App 沙盒 Documents（含 Inbox）里可直接导入的文件。
struct LocalFile: Identifiable, Equatable {
    let path: String
    let url: URL
    let name: String
    let size: Int

    var id: String { path }
    var ext: String { url.pathExtension.lowercased() }
}

/// 刷机实时阶段（用于进度条与步骤灯展示）。
enum FlashPhase: Int, Equatable {
    case idle = 0
    case validating = 1
    case connecting = 2
    case transferring = 3
    case verifying = 4
    case rebooting = 5
    case completed = 6
    case failed = 7

    var shortLabel: String {
        switch self {
        case .idle: return "待命"
        case .validating: return "1/4 校验固件"
        case .connecting: return "1/4 连接车机"
        case .transferring: return "2/4 写入固件"
        case .verifying: return "3/4 校验 MD5/CRC"
        case .rebooting: return "4/4 重启写分区"
        case .completed: return "刷写指令完成"
        case .failed: return "刷写中断/失败"
        }
    }
}

/// 刷机高频遥测快照：独立封装在 FlashLiveState 中，避免刷机期间触发整页 SwiftUI 重绘卡死。
struct FlashTelemetry: Equatable {
    var phase: FlashPhase = .idle
    var fraction: Double = 0
    var sentBytes: Int = 0
    var totalBytes: Int = 0
    var packetIndex: Int = 0
    var totalPackets: Int = 0
    var bytesPerSecond: Double = 0
    var elapsedSeconds: TimeInterval = 0
    var remainingSeconds: TimeInterval? = nil
    var retryCount: Int = 0
    var batchAck: Int = 1
    var stageText: String = "状态: 待命"
    var firmwareLabel: String = ""
    var targetEndpoint: String = ""

    static let idle = FlashTelemetry()

    var hasActivity: Bool {
        phase != .idle || fraction > 0 || totalBytes > 0
    }
}

/// 独立的刷机高频状态对象：仅由 OtaCard 内部的实时监控面板订阅，彻底解除整页重绘阻塞。
final class FlashLiveState: ObservableObject {
    @Published var telemetry = FlashTelemetry.idle
}

/// 独立的主题上传高频状态对象：仅由 ThemeCard 进度条区域订阅，避免 60ms 节流刷新触发整页重绘。
final class ThemeLiveState: ObservableObject {
    @Published var progress: Double = 0
    @Published var stage: String = "主题传输状态: 待命"
}

/// 延迟连通测试报告（连续多次 TCP 握手 RTT 采样 + 16869 主题端口探测）。
struct LatencyTestReport: Equatable {
    let host: String
    let port: UInt16
    let localIP: String?
    let sameSubnet: Bool
    let attempts: Int
    let succeeded: Int
    let rttSamplesMs: [Int]
    let themePortReachable: Bool
    let testedAt: Date
    let errorSummary: String?

    var minMs: Int? { rttSamplesMs.min() }
    var maxMs: Int? { rttSamplesMs.max() }
    var avgMs: Int? {
        guard !rttSamplesMs.isEmpty else { return nil }
        return rttSamplesMs.reduce(0, +) / rttSamplesMs.count
    }
    var isConnected: Bool { succeeded > 0 }
    var qualityLabel: String {
        guard let avg = avgMs else { return "不可达" }
        if avg < 30 { return "极佳" }
        if avg < 80 { return "良好" }
        if avg < 180 { return "一般" }
        return "偏高"
    }
}

/// Wi-Fi 通道可视化状态，用于正向绿色反馈、加载指示与顶部状态胶囊。
enum WifiLinkState: Equatable {
    case idle
    case busy(String)
    case connected(host: String, port: UInt16, localIP: String?, rttMs: Int, detail: String)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var rttMs: Int? {
        if case .connected(_, _, _, let rtt, _) = self { return rtt }
        return nil
    }
}

final class AppModel: ObservableObject {
    // MARK: BLE
    @Published var devices: [DiscoveredDevice] = []
    @Published var scanning = false
    @Published var showAllDevices = false
    @Published var bluetoothReady = false
    @Published var statusText = "未连接车辆"
    @Published var statusColor = Palette.muted
    @Published var identity: VehicleIdentity?
    @Published var tftVersionRaw: Int?
    @Published var disVersionRaw: Int?
    @Published var authenticated = false
    @Published var mtus = "-"
    @Published var busy = false
    @Published var savedKeyCount = 0

    // MARK: Wi-Fi
    @Published var wifiInfo: TftWifiInfo?
    @Published var tftIP = ""
    @Published var tftPort = "16868"
    @Published var wifiStatus = "Wi-Fi 通道状态: 待建立"
    @Published var wifiState: WifiLinkState = .idle
    @Published var localWifiIP: String? = nil
    @Published var latencyReport: LatencyTestReport?
    @Published var latencyTesting = false
    @Published var wifiBusy = false
    @Published var wifiJoining = false

    // MARK: Firmware
    @Published var firmwareChoice: FirmwareChoice = AppModel.hasBundledMios ? .mios : .custom
    @Published var importedFirmwareName: String?
    @Published var importedFirmwareData: [UInt8]?
    @Published var forceFlashEnabled = false
    @Published var interruptedFlash: OperationJournal?
    @Published var flashStage = "状态: 待命"
    @Published var flashProgress: Double = 0
    @Published var flashStats = "进度: 0% | 速率: - | 剩余: -"
    @Published var flashing = false
    /// 刷机高频遥测独立对象（不通过 AppModel 广播，防止整页重绘卡死）。
    let flashLive = FlashLiveState()

    var canForceFlash: Bool {
        firmwareChoice == .custom && importedFirmwareData != nil
    }

    var forceFlashActive: Bool {
        forceFlashEnabled && canForceFlash
    }

    var flashSpacePreflight: FlashSpacePreflight {
        FlashSpacePreflight.evaluate(storage)
    }

    // MARK: Themes
    @Published var storage: MthClient.Storage?
    @Published var storageEntries: [MthClient.DataEntry]?
    @Published var storagePath: [String] = []
    @Published var storageNote = "连接热点后查询容量，需要仪表固件 1.6.4 或兼容版本"
    @Published var smartRange: MthClient.SmartRangeStatus?
    @Published var smartRangeSupported: Bool? = nil
    @Published var smartRangeAhInput: String = UserDefaults.standard.string(forKey: "last_smart_range_ah") ?? ""
    @Published var smartRangeBusy = false
    @Published var smartRangeNote = "未查询（点击「刷新目录」或「刷新状态」读取智能续航配置）"
    @Published var catalog: MthClient.Catalog?
    @Published var themeStage = "主题传输状态: 待命"
    @Published var themeProgress: Double = 0
    @Published var themeBusy = false
    let themeLive = ThemeLiveState()
    @Published var importedThemeName: String?
    @Published var importedThemeData: [UInt8]?

    // MARK: Log
    @Published var logs: [String] = []

    // MARK: Local import
    /// App 沙盒 Documents 里的 .bin / .ntm（免选择器直接导入用）。
    @Published var localFiles: [LocalFile] = []
    /// 导入结果提示：非 nil 时界面上弹窗，避免「点了没反应」看不出失败原因。
    @Published var notice: String?

    // MARK: internals
    private let session = VehicleSession()
    private let keyStore = PairingKeyStore()
    private var flashToken: CancelToken?
    private var wifiJoinToken: CancelToken?
    private var lastAutoProbeTime: TimeInterval = 0

    static let miosAsset = FirmwareAsset(resourceName: "mios-tft",
                                         expectedSize: 4_165_157,
                                         expectedSha256: "d150fbf27ffccf94c002f0da34424456d1d4e997369b519f3092e631f6bf8eef")
    static let stockAsset = FirmwareAsset(resourceName: "Stock_TFT_2.5.15_FullAB_Rollback",
                                          expectedSize: 3_995_664,
                                          expectedSha256: "5e1ad2ce64c94f03183f2679c8ab5abc6c83dca2040d34332291b1be55db0a6a")
    static func bundledURL(_ name: String, _ ext: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: ext)
            ?? Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Resources")
    }
    static var hasBundledMios: Bool { AppModel.bundledURL(miosAsset.resourceName, "bin") != nil }
    static var hasBundledStock: Bool { AppModel.bundledURL(stockAsset.resourceName, "bin") != nil }
    static func hasBundledTheme(_ theme: BuiltinTheme) -> Bool {
        AppModel.bundledURL(theme.rawValue, "ntm") != nil
    }
    static var availableBuiltinThemes: [BuiltinTheme] {
        BuiltinTheme.allCases.filter { AppModel.hasBundledTheme($0) }
    }
    static var hasBundledTheme: Bool { !availableBuiltinThemes.isEmpty }
    var availableFirmwareChoices: [FirmwareChoice] {
        FirmwareChoice.allCases.filter { choice in
            switch choice {
            case .mios: return AppModel.hasBundledMios
            case .stock: return AppModel.hasBundledStock
            case .custom: return true
            }
        }
    }
    /// 本地导入上限：TFT 整包 4 MB 量级，留足余量；主题受 MTH1 单包 1 MB 限制。
    static let maxFirmwareImportBytes = 16 * 1024 * 1024
    static let maxThemeImportBytes = 1_048_576

    init() {
        session.onLog = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        session.onStatus = { [weak self] message in
            Task { @MainActor in self?.statusText = message }
        }
        session.onDevices = { [weak self] list in
            Task { @MainActor in self?.devices = list }
        }
        session.onIdentity = { [weak self] identity in
            Task { @MainActor in self?.handleIdentity(identity) }
        }
        session.onAuthenticated = { [weak self] in
            Task { @MainActor in self?.handleAuthenticated() }
        }
        session.onDisconnected = { [weak self] reason in
            Task { @MainActor in self?.handleDisconnected(reason) }
        }
        session.onBluetoothState = { [weak self] state in
            Task { @MainActor in
                self?.bluetoothReady = (state == .poweredOn)
                self?.log("蓝牙状态: \(AppModel.describe(state))")
            }
        }
        session.start()
        savedKeyCount = keyStore.count()
        interruptedFlash = OperationJournalStore.shared.loadInterrupted()
        log("miosflasher iOS v1.7.1 初始化完成")
        if let interrupted = interruptedFlash {
            log("[WARN] 检测到上次刷机未正常结束: \(interrupted.firmwareLabel) -> \(interrupted.targetEndpoint)（阶段: \(interrupted.phase)），请先只读核对车机状态")
        }
        log(AppModel.hasBundledMios
            ? "内置固件 #1: mios-tft.bin (\(AppModel.miosAsset.expectedSize) B)"
            : "未内置 mios-tft.bin，请从本地导入固件")
        log(AppModel.hasBundledStock
            ? "内置固件 #2: Stock_TFT_2.5.15_FullAB_Rollback.bin (\(AppModel.stockAsset.expectedSize) B)"
            : "未内置原厂回滚包，请从本地导入固件")
        if AppModel.availableBuiltinThemes.isEmpty {
            log("未内置主题包，请在「导入 .ntm」或 Documents 目录导入主题")
        } else {
            for theme in AppModel.availableBuiltinThemes {
                log("内置主题: \(theme.rawValue).ntm (\(theme.title))")
            }
        }
    }

    // MARK: - Logging

    func log(_ message: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logs.append("[\(stamp)] \(message)")
        if logs.count > 600 {
            logs.removeFirst(logs.count - 600)
        }
    }

    func clearLog() { logs.removeAll() }

    // MARK: - Local files

    /// 界面上显示的构建号，用来确认手机上装的是哪一版。
    var buildLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "build \(version)"
    }

    /// 扫描 App 自己的 Documents（含 Inbox）目录，列出可直接导入的 .bin / .ntm。
    /// Info.plist 里 UIFileSharingEnabled = true，所以用户可以在
    /// 「文件 → 我的 iPhone → MIOS Flasher」里放文件，这条路不依赖系统选择器。
    func refreshLocalFiles() {
        let fm = FileManager.default
        var roots: [URL] = []
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            roots.append(docs)
            let inbox = docs.appendingPathComponent("Inbox", isDirectory: true)
            if fm.fileExists(atPath: inbox.path) { roots.append(inbox) }
        }
        var found: [LocalFile] = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items {
                let ext = url.pathExtension.lowercased()
                guard ext == "bin" || ext == "ntm" else { continue }
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                found.append(LocalFile(path: url.path,
                                       url: url,
                                       name: url.lastPathComponent,
                                       size: values.fileSize ?? 0))
            }
        }
        found.sort { $0.name.lowercased() < $1.name.lowercased() }
        localFiles = found
        log("本机文件目录已刷新: \(found.count) 个可用文件 (.bin/.ntm)")
    }

    func importLocalFile(_ file: LocalFile, asTheme: Bool) {
        if asTheme {
            pickThemeFile(url: file.url)
        } else {
            pickFirmwareFile(url: file.url)
        }
    }

    // MARK: - BLE actions

    func toggleScan() {
        if scanning {
            session.stopScan()
            scanning = false
            return
        }
        devices = []
        session.startScan()
        scanning = true
        statusText = "正在扫描附近九号车辆..."
        statusColor = Palette.blue
    }

    func connect(_ device: DiscoveredDevice) {
        guard !busy else { return }
        busy = true
        scanStop()
        statusText = "正在连接 \(device.name)..."
        statusColor = Palette.blue
        Task { @MainActor in
            do {
                try await session.connect(device)
            } catch {
                self.busy = false
                self.statusText = error.localizedDescription
                self.statusColor = Palette.red
                self.log("[ERR] \(error.localizedDescription)")
            }
        }
    }

    private func scanStop() {
        session.stopScan()
        scanning = false
    }

    func disconnect() {
        session.disconnect()
        authenticated = false
        identity = nil
        tftVersionRaw = nil
        busy = false
    }

    private func handleIdentity(_ identity: VehicleIdentity) {
        self.identity = identity
        busy = false
        if let saved = keyStore.load(identifier: identity.serial), identity.savedKeyOnVehicle {
            log("检测到本机已保存密钥，尝试自动认证...")
            Task { @MainActor in
                do {
                    try await session.login(identity: identity, key: saved)
                } catch {
                    keyStore.remove(identifier: identity.serial)
                    self.statusText = "已清除过期密钥，请直接点击「临时配对」并按车把键确认"
                    self.statusColor = Palette.amber
                    self.log("[ERR] 自动认证未通过: \(error.localizedDescription)")
                }
            }
        } else {
            statusText = "已识别车辆，请点击「临时配对」并按车把键确认"
            statusColor = Palette.amber
        }
    }

    func pair() {
        guard let identity = identity, !busy else { return }
        busy = true
        statusText = "正在临时配对，请准备按车把键..."
        statusColor = Palette.amber
        Task { @MainActor in
            do {
                let key = try await session.pair(identity: identity)
                self.keyStore.save(identifier: identity.serial, key: key)
                self.savedKeyCount = self.keyStore.count()
                self.log("临时配对成功，密钥已保存到钥匙串")
            } catch {
                self.busy = false
                self.statusText = "临时配对失败: \(error.localizedDescription)"
                self.statusColor = Palette.red
                self.log("[ERR] \(error.localizedDescription)")
            }
        }
    }

    private func handleAuthenticated() {
        authenticated = true
        busy = false
        statusText = "已认证连接 (Encryption2 就绪)"
        statusColor = Palette.green
        log("Encryption2 认证成功！正在探测 DIS 0x01 与 TFT 0x23 版本...")
        Task { @MainActor in
            let versions = await session.probeVersions()
            self.tftVersionRaw = versions.tft
            self.disVersionRaw = versions.dis
            if let tft = versions.tft {
                self.log("TFT (0x23) reg 0x01 = 0x\(AppModel.hex4(tft)) (\(NinebotVersion.format(tft)))")
            }
            if let dis = versions.dis {
                self.log("DIS (0x01) reg 0x1A = 0x\(AppModel.hex4(dis)) (\(NinebotVersion.format(dis)))")
            }
        }
    }

    private func handleDisconnected(_ reason: String) {
        authenticated = false
        identity = nil
        busy = false
        statusText = reason
        statusColor = Palette.muted
    }

    // MARK: - Wi-Fi

    func readWifiInfo() {
        guard authenticated, !wifiBusy else {
            log("[ERR] 请先完成蓝牙连接与认证")
            return
        }
        wifiBusy = true
        wifiStatus = "Wi-Fi 通道状态: 正在读取车机 Wi-Fi 参数..."
        wifiState = .busy("正在通过蓝牙读取车机 Wi-Fi 参数...")
        Task { @MainActor in
            do {
                let info = try await session.readTftWifiInfo()
                self.wifiInfo = info
                if self.tftIP != info.ip {
                    self.tftIP = info.ip
                    self.invalidateStorage()
                    self.storageNote = "连接热点后查询容量，需要仪表固件 1.6.4 或兼容版本"
                }
                self.tftPort = String(info.otaPort)
                self.wifiStatus = "Wi-Fi 通道状态: 参数已读取，点「加入热点」连上车机 Wi-Fi，再点「延迟连通测试」"
                self.wifiState = .idle
                self.log("[Wi-Fi 信息] SSID: \(info.ssid.isEmpty ? "(空)" : info.ssid) | 密码: \(info.password.isEmpty ? "(空)" : info.password) | IP: \(info.ip) | 端口: \(info.otaPort)")
                self.refreshLocalWifiStatus(autoProbe: true)
            } catch {
                self.wifiStatus = "读取车机 Wi-Fi 信息失败: \(error.localizedDescription)"
                self.wifiState = .failed("读取车机 Wi-Fi 信息失败: \(error.localizedDescription)")
                self.log("[ERR] \(error.localizedDescription)")
            }
            self.wifiBusy = false
        }
    }

    /// 一键加入车机热点并实测是否真的连上（系统 API 需要签名带 HotspotConfiguration entitlement，
    /// 失败时自动降级为「复制密码 + 打开无线局域网设置」）。
    func joinHotspot() {
        guard !wifiBusy else { return }
        guard let info = wifiInfo, !info.ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let msg = "还没有车机 SSID，请先点「通过蓝牙读取车机 Wi-Fi 参数」"
            wifiStatus = "Wi-Fi 通道状态: \(msg)"
            wifiState = .failed(msg)
            log("[ERR] 未读到车机 SSID，无法加入热点")
            return
        }
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        let port = Int(tftPort.trimmingCharacters(in: .whitespaces)) ?? 16868
        let token = CancelToken()
        wifiJoinToken = token
        wifiBusy = true
        wifiJoining = true
        wifiStatus = "Wi-Fi 通道状态: 正在请求加入车机热点 \(info.ssid) ..."
        wifiState = .busy("正在请求加入车机热点 \(info.ssid) ...")
        log("[热点] 请求加入 SSID=\(info.ssid)，随后等待 Wi-Fi 关联并实测 \(host):\(port)")
        var lastProgressLog = ""
        HotspotJoiner.onProgress = { [weak self] msg in
            guard let self else { return }
            if msg != lastProgressLog {
                lastProgressLog = msg
                self.log("[热点] \(msg)")
            }
            self.wifiStatus = "Wi-Fi 通道状态: \(msg)"
            self.wifiState = .busy(msg)
        }
        HotspotJoiner.join(ssid: info.ssid,
                           password: info.password,
                           host: host,
                           port: port,
                           isCancelled: { token.isCancelled }) { [weak self] outcome in
            guard let self else { return }
            self.wifiBusy = false
            self.wifiJoining = false
            self.wifiJoinToken = nil
            if let ip = outcome.localIP {
                self.localWifiIP = ip
            }
            self.wifiStatus = "Wi-Fi 通道状态: \(outcome.message)"
            if outcome.joined {
                let rtt = outcome.rttMs ?? 0
                self.wifiState = .connected(host: host,
                                            port: UInt16(clamping: port),
                                            localIP: self.localWifiIP,
                                            rttMs: rtt,
                                            detail: outcome.message)
                self.triggerHaptic(.success)
                self.log("[热点] \(outcome.message)")
            } else {
                self.wifiState = .failed(outcome.message)
                self.log("[WARN] [热点] \(outcome.message)")
            }
        }
    }

    /// 取消正在进行的加入热点等待，防止系统弹窗无回调时界面一直停留在等待态。
    func cancelJoinHotspot() {
        wifiJoinToken?.cancel()
        wifiJoinToken = nil
        wifiBusy = false
        wifiJoining = false
        wifiStatus = "Wi-Fi 通道状态: 已取消加入热点，可直接点「延迟连通测试」核验连接"
        wifiState = .idle
        log("[热点] 用户取消了热点等待")
    }

    /// 刷新本机 Wi-Fi (en0) IP；切回前台时若已连入车机网段，可自动做一次轻量连通核验并给正向反馈。
    func refreshLocalWifiStatus(autoProbe: Bool = false) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        DispatchQueue.global(qos: .utility).async {
            let ip = NetworkInfo.wifiIPv4Address()
            let sameSubnet = (!host.isEmpty && ip != nil) ? NetworkInfo.sameSubnet(ip!, host) : false
            DispatchQueue.main.async {
                self.localWifiIP = ip
                guard autoProbe, sameSubnet, !self.flashing, !self.latencyTesting, !self.wifiBusy else { return }
                if !self.wifiState.isConnected {
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - self.lastAutoProbeTime >= 4.0 else { return }
                    self.lastAutoProbeTime = now
                    self.log("检测到本机已连入车机网段 (\(ip ?? "-"))，自动执行连通测试...")
                    self.runLatencyTest(samples: 2)
                }
            }
        }
    }

    /// 打开本 App 的系统设置页，「本地网络」权限开关在那里。
    func openAppSettings() {
        HotspotJoiner.openAppSettings()
    }

    /// 直接跳到系统「无线局域网」设置页。
    func openWifiSettings() {
        HotspotJoiner.openWifiSettings()
    }

    /// 延迟连通测试：连续采样多次 TCP 握手 RTT，并顺带检测 16869 主题通道，给出明确正向反馈。
    func runLatencyTest(samples: Int = 3) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        let port = UInt16(tftPort.trimmingCharacters(in: .whitespaces)) ?? 16868
        guard !host.isEmpty else {
            let msg = "请先读取车机 Wi-Fi 参数或填写目标 IP"
            wifiStatus = "Wi-Fi 通道状态: \(msg)"
            wifiState = .failed(msg)
            return
        }
        guard !latencyTesting, !flashing else { return }
        latencyTesting = true
        wifiState = .busy("正在测试 \(host):\(port) 连通性与延迟（共 \(samples) 次）...")
        wifiStatus = "Wi-Fi 通道状态: 正在测试 TCP \(host):\(port) 延迟..."

        DispatchQueue.global(qos: .userInitiated).async {
            let localIP = NetworkInfo.wifiIPv4Address()
            let sameSubnet = localIP.map { NetworkInfo.sameSubnet($0, host) } ?? false
            var rtts: [Int] = []
            var lastError: String?

            for idx in 1...samples {
                let started = Date()
                let link = TcpOtaLink(host: host, port: port)
                do {
                    try link.open(timeout: 3.0)
                    let rtt = max(1, Int((Date().timeIntervalSince(started) * 1000.0).rounded()))
                    link.close()
                    rtts.append(rtt)
                } catch {
                    link.close()
                    lastError = error.localizedDescription
                }
                if idx < samples {
                    Thread.sleep(forTimeInterval: 0.12)
                }
            }

            // 顺带快速探测主题端口 16869（仅在主端口连通时检查，避免额外等待）
            var themeReachable = false
            if !rtts.isEmpty {
                let probe = NWChannel(host: host, port: 16869)
                do {
                    try probe.open(timeout: 1.0)
                    themeReachable = true
                    probe.close()
                } catch {
                    probe.close()
                    let udp = UdpRpcChannel(host: host, attempts: 1)
                    if (try? udp.open(timeout: 0.8)) != nil,
                       (try? MthClient(channel: udp).hello(timeout: 0.5)) != nil {
                        themeReachable = true
                    }
                    udp.close()
                }
            }

            let report = LatencyTestReport(
                host: host,
                port: port,
                localIP: localIP,
                sameSubnet: sameSubnet,
                attempts: samples,
                succeeded: rtts.count,
                rttSamplesMs: rtts,
                themePortReachable: themeReachable,
                testedAt: Date(),
                errorSummary: lastError
            )

            DispatchQueue.main.async {
                self.latencyTesting = false
                self.localWifiIP = localIP
                self.latencyReport = report
                if let avg = report.avgMs, let minMs = report.minMs, let maxMs = report.maxMs {
                    let detail = "已连通 \(host):\(port) · 平均 \(avg) ms (最小 \(minMs) / 最大 \(maxMs) ms · \(report.qualityLabel)) · 成功 \(report.succeeded)/\(report.attempts)"
                    self.wifiState = .connected(host: host,
                                                port: port,
                                                localIP: localIP,
                                                rttMs: avg,
                                                detail: detail)
                    self.wifiStatus = "Wi-Fi 通道已就绪: \(detail)"
                    self.triggerHaptic(.success)
                    self.log("[连通测试] \(detail) | 本机IP=\(localIP ?? "-") | 主题16869=\(themeReachable ? "可达" : "未响应")")
                } else {
                    let reason = lastError ?? "连接超时"
                    self.wifiState = .failed("TCP \(host):\(port) 未连通（\(reason)）")
                    self.wifiStatus = "TCP 未连通 (\(reason))"
                    self.triggerHaptic(.error)
                    self.log("[ERR] 延迟连通测试失败: \(reason) (本机IP=\(localIP ?? "无"))")
                }
            }
        }
    }

    func testWifiChannel() {
        runLatencyTest(samples: 3)
    }

    // MARK: - Firmware

    func pickFirmwareFile(url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard !url.hasDirectoryPath else {
            let message = "选到的是文件夹，请选择 .bin 固件文件"
            log("[ERR] \(message)")
            notice = message
            return
        }
        do {
            let data = [UInt8](try Data(contentsOf: url))
            guard data.count <= AppModel.maxFirmwareImportBytes else {
                let message = "固件过大 (\(data.count) B)，上限 \(AppModel.maxFirmwareImportBytes) B"
                log("[ERR] \(message)")
                notice = message
                return
            }
            importedFirmwareData = data
            importedFirmwareName = url.lastPathComponent
            firmwareChoice = .custom
            forceFlashEnabled = false
            if data.count >= 4, Array(data[0..<4]) == Array("D2X5".utf8) {
                let message = "已载入本地固件 \(url.lastPathComponent) (\(data.count) B)"
                log(message)
                notice = message
            } else {
                let message = "已载入 \(url.lastPathComponent) (\(data.count) B)，非明文 D2X5 包；如需刷入加密/测试包，可开启「强刷本地 .bin」并完成倒计时确认"
                log(message)
                notice = message
            }
        } catch {
            let message = "读取固件失败: \(error.localizedDescription)"
            log("[ERR] \(message)")
            notice = message
        }
    }

    private func loadFirmware(_ choice: FirmwareChoice) throws -> (data: [UInt8], label: String) {
        switch choice {
        case .mios:
            let data = try loadBundled(AppModel.miosAsset)
            return (data, "米系 mios-tft v1.7.1")
        case .stock:
            let data = try loadBundled(AppModel.stockAsset)
            return (data, "原厂 2.5.15 回滚包")
        case .custom:
            guard let data = importedFirmwareData, let name = importedFirmwareName else {
                throw NinebotError.validation("请先选择本地固件文件")
            }
            return (data, name)
        }
    }

    private func loadBundled(_ asset: FirmwareAsset) throws -> [UInt8] {
        guard let url = AppModel.bundledURL(asset.resourceName, "bin") else {
            throw NinebotError.validation("内置固件 \(asset.resourceName).bin 缺失，请改用本地导入")
        }
        let data = [UInt8](try Data(contentsOf: url))
        guard data.count == asset.expectedSize else {
            throw NinebotError.validation("文件大小不匹配: \(data.count) != \(asset.expectedSize)")
        }
        let sha = Hex.encode(SHA256Hash.hash(data))
        guard sha.caseInsensitiveCompare(asset.expectedSha256) == .orderedSame else {
            throw NinebotError.validation("SHA-256 校验失败: \(sha)")
        }
        return data
    }

    func selectFirmwareChoice(_ choice: FirmwareChoice) {
        firmwareChoice = choice
        if choice != .custom {
            forceFlashEnabled = false
        }
    }

    func setForceFlashEnabled(_ enabled: Bool) {
        guard !enabled || canForceFlash else {
            forceFlashEnabled = false
            notice = "请先导入本地自定义 .bin 固件，再开启强制刷入"
            return
        }
        forceFlashEnabled = enabled
        if enabled {
            log("[WARN] 已开启本地 .bin 强制刷入模式：将跳过 D2X5 头与分区结构校验，刷写前需 10 秒倒计时确认")
        } else {
            log("已关闭强制刷入模式，恢复完整 D2X5 四分区校验")
        }
    }

    func dismissInterruptedFlash() {
        OperationJournalStore.shared.clear()
        interruptedFlash = nil
        log("已清除上次中断刷机的提醒记录")
    }

    /// Parses + fully validates the selected firmware package and dumps the
    /// partition table into the log, exactly like the Android 固件包生态链 check.
    func inspectFirmware() {
        let choice = firmwareChoice
        let force = forceFlashActive
        flashStage = force ? "状态: 正在计算强刷包 MD5..." : "状态: 正在解析并校验固件包..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (data, label) = try self.loadFirmware(choice)
                let info = force
                    ? try FirmwareValidator.forceValidate(data)
                    : try FirmwareValidator.validate(data)
                let partitionLines = info.partitions.map { "\($0.name): \($0.size) B, md5=\(Hex.encode($0.md5))" }
                self.ui {
                    if info.isForced {
                        self.flashStage = "校验通过（强刷模式）: \(label) | \(info.totalBytes) B | MD5 \(Hex.encode(Array(info.md5[0..<6])))..."
                        self.log("[WARN] 强刷包基础检查通过: \(label), 总长 \(info.totalBytes) B, MD5=\(Hex.encode(info.md5))（已跳过 D2X5/分区校验）")
                    } else {
                        self.flashStage = "校验通过: \(label) | 版本 \(info.versionLabel) | \(info.totalBytes) B"
                        self.log("固件包校验通过: \(label), fwVer=\(info.firmwareVersion), 总长 \(info.totalBytes) B")
                        for line in partitionLines { self.log("  · \(line)") }
                    }
                }
            } catch {
                self.ui {
                    self.flashStage = "固件包校验失败: \(error.localizedDescription)"
                    self.log("[ERR] 固件包校验失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func startFlash(force: Bool = false) {
        guard !busy, !flashing, !themeBusy else {
            log("[ERR] 当前有任务正在进行中，请稍候")
            return
        }
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else {
            flashStage = "状态: 请先读取车机 Wi-Fi 参数并填入 IP"
            return
        }
        let port = UInt16(tftPort.trimmingCharacters(in: .whitespaces)) ?? 16868
        let choice = firmwareChoice
        let useForce = force && canForceFlash
        let endpoint = "\(host):\(port)"
        invalidateStorage()
        storageNote = "固件操作结束后请重新查询"
        flashing = true
        flashProgress = 0
        flashStage = useForce ? "状态: 正在准备强刷固件包..." : "状态: 正在校验固件包..."
        flashLive.telemetry = FlashTelemetry(
            phase: .validating,
            fraction: 0,
            stageText: useForce ? "强刷模式：计算整包 MD5 并执行刷前预检..." : "正在校验固件包与分区 MD5...",
            firmwareLabel: choice.shortTitle,
            targetEndpoint: endpoint
        )
        UIApplication.shared.isIdleTimerDisabled = true
        let token = CancelToken()
        flashToken = token
        log("开始刷机\(useForce ? "（强刷模式）" : ""): \(choice.shortTitle) -> \(endpoint)")

        DispatchQueue.global(qos: .userInitiated).async {
            let link = TcpOtaLink(host: host, port: port)
            var lastUiPush: TimeInterval = 0
            var journalArmed = false
            do {
                let (data, label) = try self.loadFirmware(choice)
                let info = useForce
                    ? try FirmwareValidator.forceValidate(data)
                    : try FirmwareValidator.validate(data)
                let totalPackets = (data.count + TftOtaSession.chunkSize - 1) / TftOtaSession.chunkSize

                // 刷前轻量 /data 空间预检（仅在 16869 可达时提示，绝不阻塞原厂 2.5.15 固件刷入）
                if let preflightClient = try? self.openThemeChannel(host: host, probeTimeout: 0.45) {
                    let mth = MthClient(channel: preflightClient)
                    let preStorage = try? mth.storageInfo()
                    mth.close()
                    let preflight = FlashSpacePreflight.evaluate(preStorage)
                    switch preflight {
                    case .ok(let summary):
                        self.ui {
                            if let preStorage { self.storage = preStorage }
                            self.log("[预检] \(summary)")
                        }
                    case .warning(let summary, _):
                        self.ui {
                            if let preStorage { self.storage = preStorage }
                            self.log("[WARN] [预检] \(summary)")
                        }
                    case .unavailable:
                        break
                    }
                }

                self.ui {
                    self.log("固件校验通过\(useForce ? "（强刷）" : ""): \(label) | \(info.versionLabel) | \(info.totalBytes) B | MD5 \(Hex.encode(Array(info.md5[0..<6])))")
                    self.flashLive.telemetry.phase = .connecting
                    self.flashLive.telemetry.firmwareLabel = label
                    self.flashLive.telemetry.totalBytes = info.totalBytes
                    self.flashLive.telemetry.totalPackets = totalPackets
                    self.flashLive.telemetry.stageText = "正在连接车机 \(endpoint)..."
                }
                try link.open(timeout: 4.5)
                OperationJournalStore.shared.save(OperationJournal(
                    firmwareLabel: label,
                    targetEndpoint: endpoint,
                    totalBytes: info.totalBytes,
                    isForced: useForce,
                    phase: "BEGIN 握手"
                ))
                journalArmed = true
                self.ui { self.interruptedFlash = nil }

                let session = TftOtaSession(link: link, firmware: data, packageInfo: info)
                try session.run(stage: { message in
                    let phase: FlashPhase
                    if message.contains("CRC") && message.contains("等待车机校验") {
                        phase = .verifying
                        OperationJournalStore.shared.updatePhase("CRC/MD5 校验")
                    } else if message.contains("RESET") {
                        phase = .rebooting
                        OperationJournalStore.shared.updatePhase("发送 RESET 重启")
                    } else if message.contains("刷机指令已完成") {
                        phase = .completed
                    } else if message.contains("BEGIN 握手成功") || message.contains("重传") {
                        phase = .transferring
                        OperationJournalStore.shared.updatePhase("写入分包中")
                    } else {
                        phase = .connecting
                    }
                    self.ui {
                        self.flashLive.telemetry.phase = phase
                        self.flashLive.telemetry.stageText = message
                        self.log(message)
                    }
                }, progress: { progress in
                    let now = ProcessInfo.processInfo.systemUptime
                    let isEdge = progress.packetIndex == 0 || progress.packetIndex >= progress.totalPackets || progress.percent >= 100
                    if !isEdge && (now - lastUiPush) < 0.12 { return }
                    lastUiPush = now
                    let fraction = progress.totalBytes > 0
                        ? min(1.0, Double(progress.sentBytes) / Double(progress.totalBytes))
                        : Double(progress.percent) / 100.0
                    let remainingBytes = max(0, progress.totalBytes - progress.sentBytes)
                    let eta: TimeInterval? = progress.bytesPerSecond > 1.0
                        ? Double(remainingBytes) / progress.bytesPerSecond
                        : nil
                    self.ui {
                        var t = self.flashLive.telemetry
                        if t.phase == .connecting || t.phase == .validating {
                            t.phase = .transferring
                        }
                        t.fraction = fraction
                        t.sentBytes = progress.sentBytes
                        t.totalBytes = progress.totalBytes
                        t.packetIndex = progress.packetIndex
                        t.totalPackets = progress.totalPackets
                        t.bytesPerSecond = progress.bytesPerSecond
                        t.elapsedSeconds = progress.elapsedSeconds
                        t.remainingSeconds = eta
                        t.retryCount = progress.retryCount
                        t.batchAck = progress.batchAck
                        self.flashLive.telemetry = t
                    }
                }, isCancelled: { token.isCancelled })
                link.close()
                OperationJournalStore.shared.markCompleted()
                self.ui {
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.flashing = false
                    self.flashProgress = 1
                    self.interruptedFlash = nil
                    self.flashStage = "状态: 刷机指令已完成，等待仪表写入并重启（30-60 秒）"
                    var t = self.flashLive.telemetry
                    t.phase = .completed
                    t.fraction = 1.0
                    t.remainingSeconds = 0
                    t.stageText = "刷机指令已完成！请保持车辆通电等待仪表写完分区并重启（约 30-60 秒）"
                    self.flashLive.telemetry = t
                    self.triggerHaptic(.success)
                    self.log("刷机完成: \(label)")
                }
            } catch {
                link.close()
                if journalArmed {
                    OperationJournalStore.shared.updatePhase("中途失败: \(error.localizedDescription)")
                }
                self.ui {
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.flashing = false
                    if journalArmed {
                        self.interruptedFlash = OperationJournalStore.shared.loadInterrupted()
                    }
                    self.flashStage = "状态: 刷机失败 - \(error.localizedDescription)"
                    var t = self.flashLive.telemetry
                    t.phase = .failed
                    t.stageText = "刷机失败: \(error.localizedDescription)"
                    self.flashLive.telemetry = t
                    self.triggerHaptic(.error)
                    self.log("[ERR] 刷机失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func cancelFlash() {
        flashToken?.cancel()
        log("已请求取消刷机（当前包发送完成后停止）")
    }

    // MARK: - Themes

    /// 打开主题通道：与 Android `ThemeUploadClient.openSession(ctx, host, false)` 一致 ——
    /// UDP 16869 优先、TCP 16869 兜底。旧版只走 TCP 且严格单帧校验，
    /// 目录/切换/上传中途只要车机插入一个非常规包就整体失败。
    private func openThemeChannel(host: String, probeTimeout: TimeInterval = 0.6) throws -> RpcChannel {
        let udp = UdpRpcChannel(host: host, attempts: 2)
        do {
            try udp.open(timeout: 2.0)
            _ = try MthClient(channel: udp).hello(timeout: probeTimeout)
            // 探测通过后恢复与 Android 一致的 MAX_UDP_RETRIES = 5（DATA 3.75s / COMMIT 14s）
            udp.attempts = 5
            log("主题通道: UDP 16869 已连通")
            return udp
        } catch {
            udp.close()
            log("UDP 16869 不可用（\(error.localizedDescription)），改用 TCP 16869...")
        }
        let tcp = TcpRpcChannel(host: host)
        do {
            try tcp.open(timeout: 2.5)
            _ = try MthClient(channel: tcp).hello(timeout: 3.0)
            log("主题通道: TCP 16869 已连通")
            return tcp
        } catch {
            tcp.close()
            throw NinebotError.transport("连接车机 \(host):16869 失败（UDP/TCP 均无响应）。若刚刷完固件，请先在卡片 2 重新读取 Wi-Fi 参数并测试连通。")
        }
    }

    /// 每个会话都带 `channelFactory`：上传中途断链时重开通道并从已确认偏移续传，
    /// 而不是像旧版那样在 52.1% 处直接失败。
    private func makeThemeClient(host: String) throws -> MthClient {
        let client = MthClient(channel: try openThemeChannel(host: host))
        client.channelFactory = { [weak self] in
            guard let self else { throw NinebotError.transport("会话已结束，无法重连") }
            return try self.openThemeChannel(host: host)
        }
        return client
    }

    enum StorageAction {
        case query
        case browse([String])
        case clean(MthClient.Storage)
    }

    func manageStorage(_ action: StorageAction) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !themeBusy, !flashing, !wifiBusy else { return }
        guard !host.isEmpty else {
            storageNote = "请先在卡片 ② 读取仪表 Wi-Fi 参数并连接热点"
            return
        }
        let isCleaning: Bool
        switch action {
        case .query:
            isCleaning = false
            invalidateStorage()
            storageNote = "正在读取 /data 容量…"
        case .clean(let expected):
            guard storage == expected, expected.hasOrphans else { return }
            isCleaning = true
            invalidateStorage()
            storageNote = "正在核对容量并清理 MiOS 残留…"
        case .browse:
            isCleaning = false
            storageNote = "正在读取目录…"
        }
        themeBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                defer { client.close() }
                switch action {
                case .browse(let path):
                    let items = try client.dataDirectory(path)
                    self.ui {
                        self.themeBusy = false
                        guard self.tftIP.trimmingCharacters(in: .whitespaces) == host else { return }
                        self.storagePath = path
                        self.storageEntries = items
                        self.storageNote = "只读目录 · \(items.count) 项"
                    }
                case .query, .clean:
                    let result: MthClient.Storage
                    if case .clean(let previous) = action {
                        result = try client.cleanOrphans(expected: previous)
                    } else {
                        result = try client.storageInfo()
                    }
                    self.ui {
                        self.themeBusy = false
                        guard self.tftIP.trimmingCharacters(in: .whitespaces) == host else { return }
                        self.storage = result
                        self.storageNote = isCleaning
                            ? "仪表报告已回收 \(result.reclaimedFiles) 个文件，共 \(result.reclaimedBytes) B"
                            : "容量由仪表返回 · 本次查询未请求清理"
                        self.log("\(self.storageNote) /data 总计 \(result.totalBytes) B，已用 \(result.usedBytes) B，可用 \(result.freeBytes) B，MiOS \(result.miosBytes) B，残留 \(result.orphanBytes) B")
                    }
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    let prefix = isCleaning ? "清理未确认，请重新查询容量。" : "读取失败。"
                    self.storageNote = prefix + error.localizedDescription
                    self.log("[ERR] \(self.storageNote)")
                }
            }
        }
    }

    func handleTftIPChanged() {
        invalidateStorage()
        wifiState = .idle
        latencyReport = nil
        storageNote = "连接热点后查询容量，需要仪表固件 1.6.4 或兼容版本"
        smartRange = nil
        smartRangeSupported = nil
        smartRangeNote = "未查询（点击「刷新目录」或「刷新状态」读取智能续航配置）"
    }

    private func invalidateStorage() {
        storage = nil
        storageEntries = nil
        storagePath = []
    }

    func refreshCatalog() {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !flashing, !themeBusy else { return }
        themeBusy = true
        themeLive.progress = 0
        themeStage = "主题传输状态: 正在查询主题目录、/data 容量与智能续航..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                defer { client.close() }
                let catalog = try client.catalog()
                let storageResult = try? client.storageInfo()
                var srResult: MthClient.SmartRangeStatus?
                var srSupported: Bool?
                do {
                    srResult = try client.smartRangeStatus()
                    srSupported = (srResult != nil)
                } catch {
                    srSupported = nil
                }
                self.ui {
                    self.themeBusy = false
                    self.catalog = catalog
                    if let s = storageResult {
                        self.storage = s
                        self.storageNote = "已更新 /data 存储占用"
                    }
                    if let supported = srSupported {
                        self.applySmartRangeStatus(srResult, supported: supported)
                    }
                    self.themeStage = "主题传输状态: 目录与状态刷新完成 (seq=\(catalog.seq), 激活 #\(catalog.activeSlot == MthClient.builtinSlot ? "内置" : String(catalog.activeSlot)))"
                    self.log("目录刷新: 激活=\(catalog.activeSlot) state=\(catalog.activeState) seq=\(catalog.seq) 上限=\(catalog.maxThemeBytes) B")
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "主题查询失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Smart Range v2

    func parseSmartRangeInputDeciAh() -> Int? {
        let trimmed = smartRangeAhInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return Int((value * 10.0).rounded())
    }

    private func applySmartRangeStatus(_ status: MthClient.SmartRangeStatus?, supported: Bool) {
        smartRangeSupported = supported
        smartRange = status
        if !supported {
            smartRangeNote = "当前车机固件暂不支持智能续航 v2 (0x40/0x41)，请先在卡片 ③ 刷入 v1.7.1 最新固件"
            return
        }
        guard let status else { return }
        if status.capacityDah >= MthClient.rangeCapMinDah {
            let formatted = (status.capacityDah % 10 == 0)
                ? "\(status.capacityDah / 10)"
                : String(format: "%.1f", Double(status.capacityDah) / 10.0)
            smartRangeAhInput = formatted
            UserDefaults.standard.set(formatted, forKey: "last_smart_range_ah")
        }
        if status.isEnabled {
            smartRangeNote = String(format: "智能续航已生效: %.1f Ah | 当前表显 %.1f km (预计满电 %.1f km)",
                                    Double(status.capacityDah) / 10.0,
                                    Double(status.dispRangeDkm) / 10.0,
                                    Double(status.fullRangeDkm) / 10.0)
        } else {
            smartRangeNote = String(format: "未启用（当前使用原厂续航 %.1f km）", Double(status.stockRangeDkm) / 10.0)
        }
    }

    func refreshSmartRange() {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !flashing, !themeBusy, !smartRangeBusy else { return }
        smartRangeBusy = true
        smartRangeNote = "正在查询车机智能续航状态..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                defer { client.close() }
                let status = try client.smartRangeStatus()
                self.ui {
                    self.smartRangeBusy = false
                    self.applySmartRangeStatus(status, supported: status != nil)
                    if let s = status {
                        self.log(String(format: "[16869] 智能续航状态: enabled=%@ cap=%.1fAh disp=%.1fkm full=%.1fkm qEff=%.1fmAh/km seq=%u",
                                        s.isEnabled ? "Y" : "N",
                                        Double(s.capacityDah) / 10.0,
                                        Double(s.dispRangeDkm) / 10.0,
                                        Double(s.fullRangeDkm) / 10.0,
                                        Double(s.qEff01mAh) / 10.0,
                                        s.seq))
                    } else {
                        self.log("[16869] 车机暂不支持智能续航 v2 (0x40)")
                    }
                }
            } catch {
                self.ui {
                    self.smartRangeBusy = false
                    self.smartRangeNote = "智能续航查询失败: \(error.localizedDescription)"
                    self.log("[ERR] 智能续航查询失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func submitSmartRangeConfig(capacityDah: Int, resetLearning: Bool) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !flashing, !themeBusy, !smartRangeBusy else { return }
        smartRangeBusy = true
        if capacityDah == 0 {
            smartRangeNote = "正在关闭智能续航并恢复原厂续航..."
        } else {
            let ahText = String(format: "%.1f", Double(capacityDah) / 10.0)
            smartRangeNote = resetLearning
                ? "正在重置 \(ahText) Ah 学习曲线..."
                : "正在向车机写入智能续航配置 (\(ahText) Ah)..."
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                defer { client.close() }
                let updated = try client.configureSmartRange(capacityDah: capacityDah, resetLearning: resetLearning)
                self.ui {
                    self.smartRangeBusy = false
                    self.applySmartRangeStatus(updated, supported: true)
                    self.triggerHaptic(.success)
                    if capacityDah == 0 {
                        self.smartRangeNote = "已关闭智能续航，车机已恢复原厂续航显示"
                        self.log("[16869] 已关闭智能续航并恢复原厂续航")
                    } else {
                        self.log(String(format: "[16869] 智能续航配置成功: %.1f Ah (reset=%@) -> 表显 %.1f km / 满电 %.1f km",
                                        Double(updated.capacityDah) / 10.0,
                                        resetLearning ? "Y" : "N",
                                        Double(updated.dispRangeDkm) / 10.0,
                                        Double(updated.fullRangeDkm) / 10.0))
                    }
                }
            } catch {
                self.ui {
                    self.smartRangeBusy = false
                    self.smartRangeNote = "智能续航配置失败: \(error.localizedDescription)"
                    self.triggerHaptic(.error)
                    self.log("[ERR] 智能续航配置失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func pickThemeFile(url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard !url.hasDirectoryPath else {
            let message = "选到的是文件夹，请选择 .ntm 主题文件"
            log("[ERR] \(message)")
            notice = message
            return
        }
        do {
            let data = [UInt8](try Data(contentsOf: url))
            guard data.count <= AppModel.maxThemeImportBytes else {
                let message = "主题包过大 (\(data.count) B)，上限 \(AppModel.maxThemeImportBytes) B"
                log("[ERR] \(message)")
                notice = message
                return
            }
            importedThemeData = data
            importedThemeName = url.lastPathComponent
            if data.count >= 4, Array(data[0..<4]) == Array("NTM1".utf8) {
                let message = "已载入本地主题 \(url.lastPathComponent) (\(data.count) B)"
                log(message)
                notice = message
            } else {
                let message = "已载入 \(url.lastPathComponent) (\(data.count) B)，但不是 NTM1 主题包，无法上传"
                log(message)
                notice = message
            }
        } catch {
            let message = "读取主题失败: \(error.localizedDescription)"
            log("[ERR] \(message)")
            notice = message
        }
    }

    func uploadTheme(builtinTheme: BuiltinTheme? = nil, parkToBuiltinFirst: Bool = false) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !flashing, !themeBusy else { return }
        invalidateStorage()
        storageNote = "主题变动后请重新查询容量"
        themeBusy = true
        themeProgress = 0
        themeStage = parkToBuiltinFirst ? "一键启用：正在校验主题包..." : "正在准备主题包..."
        themeLive.progress = 0
        themeLive.stage = themeStage
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let data: [UInt8]
                let label: String
                if let theme = builtinTheme {
                    guard let url = AppModel.bundledURL(theme.rawValue, "ntm") else {
                        throw NinebotError.validation("内置 \(theme.title) 主题缺失，请改用本地主题导入")
                    }
                    data = [UInt8](try Data(contentsOf: url))
                    label = theme.fileLabel
                } else {
                    guard let data0 = self.importedThemeData, let name = self.importedThemeName else {
                        throw NinebotError.validation("请先选择本地 .ntm 主题包")
                    }
                    data = data0
                    label = name
                }
                let package = try NtmPackage.validate(data)
                self.ui { self.log("主题包校验通过: \(package.displayLabel) | \(package.totalBytes) B | CRC 0x\(String(format: "%08X", package.fullCrc32))") }
                let client = try self.makeThemeClient(host: host)
                defer { client.close() }

                if parkToBuiltinFirst {
                    self.ui {
                        self.themeStage = "一键启用 1/3：检查当前槽位..."
                        self.themeLive.stage = self.themeStage
                    }
                    let current = try client.catalog()
                    if current.activeSlot != MthClient.builtinSlot {
                        self.ui {
                            self.themeStage = "一键启用 1/3：先切回内置默认主题..."
                            self.themeLive.stage = self.themeStage
                            self.log("[一键启用] 当前激活槽位 #\(current.activeSlot)，先自动切回内置默认主题")
                        }
                        do {
                            _ = try client.select(slot: MthClient.builtinSlot,
                                                  expectedSeq: current.seq,
                                                  expectedCrc: 0,
                                                  enforceIdentity: false,
                                                  timeout: 4.0)
                        } catch let status as MthStatusError {
                            throw status
                        } catch {
                            Thread.sleep(forTimeInterval: 0.35)
                            if let check = try? client.catalog(), check.activeSlot == MthClient.builtinSlot {
                                self.ui { self.log("[一键启用] 目录核对确认已切回内置默认主题") }
                            } else {
                                throw error
                            }
                        }
                        Thread.sleep(forTimeInterval: 0.35)
                    }
                    self.ui {
                        self.themeStage = "一键启用 2/3：正在上传并激活 \(label)..."
                        self.themeLive.stage = self.themeStage
                    }
                }

                var lastProgressTick: TimeInterval = 0
                let slot = try client.upload(package, data: data, autoActivate: true) { offset, total, message in
                    let now = ProcessInfo.processInfo.systemUptime
                    let isDataTick = message.hasPrefix("已上传 ") && offset > 0 && offset < total
                    if isDataTick && (now - lastProgressTick) < 0.06 { return }
                    lastProgressTick = now
                    self.ui {
                        self.themeLive.progress = total > 0 ? Double(offset) / Double(total) : 0
                        self.themeLive.stage = "\(message)"
                    }
                }
                if parkToBuiltinFirst {
                    self.ui {
                        self.themeStage = "一键启用 3/3：核对车机目录与激活槽位..."
                        self.themeLive.stage = self.themeStage
                    }
                    Thread.sleep(forTimeInterval: 0.35)
                }
                let catalog = try client.catalog()
                let matched = catalog.slots.contains { $0.used && $0.slot == slot && $0.crc32 == package.fullCrc32 }
                self.ui {
                    self.themeBusy = false
                    self.themeProgress = 1
                    self.themeLive.progress = 1
                    let doneText: String
                    if catalog.activeSlot != slot || !matched {
                        doneText = "上传后目录核验不一致 (激活 #\(catalog.activeSlot), 期望 #\(slot))"
                    } else {
                        doneText = parkToBuiltinFirst
                            ? "一键启用成功: \(label) -> 槽位 #\(slot)"
                            : "主题切换成功: \(label) -> 槽位 #\(slot)"
                    }
                    self.themeStage = doneText
                    self.themeLive.stage = doneText
                    self.catalog = catalog
                    self.triggerHaptic(.success)
                    self.log("\(parkToBuiltinFirst ? "[一键启用]" : "主题上传")完成: \(label) -> 槽位 #\(slot)")
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    let failText = "\(parkToBuiltinFirst ? "一键启用" : "主题上传")失败: \(error.localizedDescription)"
                    self.themeStage = failText
                    self.themeLive.stage = failText
                    self.triggerHaptic(.error)
                    self.log("[ERR] \(failText)")
                }
            }
        }
    }

    func selectSlot(_ slot: Int) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        let isBuiltin = (slot == MthClient.builtinSlot)
        guard !host.isEmpty, !flashing, !themeBusy else { return }
        if !isBuiltin && catalog == nil { return }
        let currentCatalog = catalog
        let target = currentCatalog?.slots.first { $0.slot == slot }
        let slotLabel = isBuiltin ? "内置默认主题" : "槽位 #\(slot)"
        themeBusy = true
        themeLive.progress = 0
        themeStage = isBuiltin ? "正在切回内置默认主题..." : "正在切换主题 -> 槽位 #\(slot) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                defer { client.close() }
                var activeSlot: Int?
                do {
                    let result = try client.select(slot: slot,
                                                   expectedSeq: currentCatalog?.seq ?? 0,
                                                   expectedCrc: target?.crc32 ?? 0,
                                                   enforceIdentity: !isBuiltin && currentCatalog != nil,
                                                   timeout: 4.0)
                    activeSlot = result.activeSlot
                } catch let status as MthStatusError {
                    throw status
                } catch {
                    // 切换只写小索引文件，若应答包偶发丢失，核对一次目录即可确认是否已切成功
                    Thread.sleep(forTimeInterval: 0.35)
                    if let check = try? client.catalog(), check.activeSlot == slot {
                        self.ui {
                            self.themeBusy = false
                            self.catalog = check
                            self.themeStage = isBuiltin ? "已切回内置默认主题（目录核对确认）" : "主题切换成功: \(slotLabel)"
                            self.log("切换 \(slotLabel) -> 激活 #\(check.activeSlot)（目录核对确认）")
                        }
                        return
                    }
                    throw error
                }
                Thread.sleep(forTimeInterval: 0.35)
                let fresh = try? client.catalog()
                let resolved = fresh?.activeSlot ?? activeSlot ?? slot
                self.ui {
                    self.themeBusy = false
                    if let fresh { self.catalog = fresh }
                    if resolved == slot {
                        self.themeStage = isBuiltin ? "已切回内置默认主题" : "主题切换成功: \(slotLabel)"
                    } else {
                        self.themeStage = "切换未生效: 当前激活 #\(resolved == MthClient.builtinSlot ? "内置" : String(resolved))"
                    }
                    self.log("切换 \(slotLabel) -> 激活 #\(resolved)")
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "切换失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    func deleteSlot(_ slot: Int) {
        let host = tftIP.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !flashing, !themeBusy, let catalog = catalog else { return }
        let target = catalog.slots.first { $0.slot == slot }
        invalidateStorage()
        storageNote = "主题变动后请重新查询容量"
        themeBusy = true
        themeLive.progress = 0
        themeStage = "正在删除槽位 #\(slot) ..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try self.makeThemeClient(host: host)
                defer { client.close() }
                try client.delete(slot: slot,
                                  expectedSeq: catalog.seq,
                                  expectedCrc: target?.crc32 ?? 0,
                                  enforceIdentity: true)
                self.ui {
                    self.themeStage = "已删除外部主题: 槽位 #\(slot)，正在刷新目录..."
                    self.log("删除槽位 #\(slot)")
                }
                // 复用当前通道并稍等车机完成 Flash 同步，避免立即重连撞车卡住刷新
                Thread.sleep(forTimeInterval: 0.35)
                let fresh = try? client.catalog()
                self.ui {
                    self.themeBusy = false
                    if let fresh {
                        self.catalog = fresh
                        self.themeStage = "已删除槽位 #\(slot)（当前激活: \(fresh.activeSlot == MthClient.builtinSlot ? "内置主题" : "槽位 #\(fresh.activeSlot)")）"
                        self.log("目录刷新: 激活=\(fresh.activeSlot) seq=\(fresh.seq) 上限=\(fresh.maxThemeBytes) B")
                    } else {
                        self.themeStage = "已删除槽位 #\(slot)，请点「刷新目录」同步列表"
                    }
                }
            } catch {
                self.ui {
                    self.themeBusy = false
                    self.themeStage = "删除失败: \(error.localizedDescription)"
                    self.log("[ERR] \(error.localizedDescription)")
                }
            }
        }
    }

    func clearSavedKeys() {
        keyStore.clearAll()
        savedKeyCount = keyStore.count()
        log("已清除本机保存的配对密钥")
    }

    // MARK: - helpers

    private func ui(_ work: @escaping () -> Void) {
        DispatchQueue.main.async(execute: work)
    }

    private func triggerHaptic(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
    }

    var versionBanner: (text: String, color: Color) {
        guard let raw = tftVersionRaw else {
            return ("TFT 版本核验: 未读到版本寄存器（请在车机「关于本车」确认 TFT 为 2.5.15）", Palette.amber)
        }
        if raw == NinebotVersion.tft215Raw {
            return ("TFT 版本核验: \(NinebotVersion.format(raw)) (0x025F) [已匹配 2.5.15，可安全刷入完整 4 分区 A/B 包]", Palette.green)
        }
        return ("警告: 检测到 TFT 版本 \(NinebotVersion.format(raw))，非 2.5.15！请先在官方 App 升级后再刷入！", Palette.red)
    }

    var isNinebotTarget: Bool {
        identity != nil || authenticated
    }

    static func hex4(_ value: Int) -> String {
        let text = String(value & 0xFFFF, radix: 16, uppercase: true)
        return String(repeating: "0", count: Swift.max(0, 4 - text.count)) + text
    }

    static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "已开启"
        case .poweredOff: return "未开启"
        case .unauthorized: return "未授权"
        case .unsupported: return "不支持"
        case .resetting: return "重置中"
        default: return "未知"
        }
    }
}

struct Palette {
    static let background = Color(red: 0.043, green: 0.059, blue: 0.090)   // #0b0f17
    static let card = Color(red: 0.075, green: 0.106, blue: 0.169)         // #131b2b
    static let subCard = Color(red: 0.047, green: 0.075, blue: 0.125)      // #0c1320
    static let surface = Color(red: 0.118, green: 0.161, blue: 0.231)      // #1e293b
    static let stroke = Color(red: 0.133, green: 0.188, blue: 0.290)       // #22304a
    static let text = Color(red: 0.945, green: 0.961, blue: 0.976)         // #f1f5f9
    static let muted = Color(red: 0.580, green: 0.639, blue: 0.722)        // #94a3b8
    static let blue = Color(red: 0.220, green: 0.741, blue: 0.973)         // #38bdf8
    static let cyan = Color(red: 0.133, green: 0.827, blue: 0.933)         // #22d3ee
    static let green = Color(red: 0.133, green: 0.773, blue: 0.369)        // #22c55e
    static let amber = Color(red: 0.961, green: 0.620, blue: 0.043)        // #f59e0b
    static let orange = Color(red: 1.000, green: 0.420, blue: 0.102)       // #ff6b1a
    static let red = Color(red: 0.973, green: 0.443, blue: 0.443)          // #f87171
    static let logBg = Color(red: 0.031, green: 0.051, blue: 0.086)        // #080d16
    static let logText = Color(red: 0.576, green: 0.773, blue: 0.992)      // #93c5fd
}
