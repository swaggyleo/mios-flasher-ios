import Foundation

/// 刷机中断守卫记录：写入前落盘，正常完成或未开始写入时清除；
/// 若 App 在刷写中途被系统杀掉或异常退出，下次启动仅只读提示，绝不自动继续危险写入。
public struct OperationJournal: Codable, Equatable, Sendable {
    public let firmwareLabel: String
    public let targetEndpoint: String
    public let totalBytes: Int
    public let isForced: Bool
    public var phase: String
    public let startedAt: Date
    public var updatedAt: Date
    public var completed: Bool

    public init(firmwareLabel: String,
                targetEndpoint: String,
                totalBytes: Int,
                isForced: Bool,
                phase: String,
                startedAt: Date = Date(),
                updatedAt: Date = Date(),
                completed: Bool = false) {
        self.firmwareLabel = firmwareLabel
        self.targetEndpoint = targetEndpoint
        self.totalBytes = totalBytes
        self.isForced = isForced
        self.phase = phase
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.completed = completed
    }
}

public final class OperationJournalStore {
    public static let shared = OperationJournalStore()

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "mios_flash_operation_journal_v1") {
        self.defaults = defaults
        self.key = key
    }

    public func save(_ journal: OperationJournal) {
        guard let data = try? JSONEncoder().encode(journal) else { return }
        defaults.set(data, forKey: key)
    }

    public func load() -> OperationJournal? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(OperationJournal.self, from: data)
    }

    /// 仅当存在未完成的写入记录时返回，供启动后展示只读提醒横幅。
    public func loadInterrupted() -> OperationJournal? {
        guard let journal = load(), !journal.completed else { return nil }
        return journal
    }

    public func markCompleted() {
        guard var journal = load() else { return }
        journal.completed = true
        journal.phase = "已完成"
        journal.updatedAt = Date()
        save(journal)
    }

    public func updatePhase(_ phase: String) {
        guard var journal = load(), !journal.completed else { return }
        journal.phase = phase
        journal.updatedAt = Date()
        save(journal)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }
}

/// 刷前 `/data` 存储空间预检策略：用于提前发现剩余空间紧张或 MiOS 残留，降低刷写/回滚阶段触发 status=3/4 的概率。
public enum FlashSpacePreflight: Equatable, Sendable {
    public static let recommendedFreeBytes: Int = 512 * 1024

    case ok(summary: String)
    case warning(summary: String, hasOrphans: Bool)
    case unavailable

    public static func evaluate(_ storage: MthClient.Storage?) -> FlashSpacePreflight {
        guard let storage, storage.totalBytes > 0 else { return .unavailable }
        let freeMB = Double(storage.freeBytes) / 1_048_576.0
        let totalMB = Double(storage.totalBytes) / 1_048_576.0
        let freeText = String(format: "%.2f / %.2f MiB", freeMB, totalMB)
        if storage.freeBytes < recommendedFreeBytes {
            let orphanHint = storage.hasOrphans
                ? "（含 \(storage.orphanBytes / 1024) KB MiOS 残留，建议先在「主题 → 存储」清理残留）"
                : "（建议先在「主题」删除不用的外部主题腾出空间）"
            return .warning(summary: "/data 可用空间偏低：\(freeText)\(orphanHint)",
                            hasOrphans: storage.hasOrphans)
        }
        if storage.hasOrphans {
            return .warning(summary: "/data 可用 \(freeText)，检测到 \(storage.orphanBytes / 1024) KB MiOS 残留，建议先清理后再刷",
                            hasOrphans: true)
        }
        return .ok(summary: "/data 可用 \(freeText)，空间充足")
    }
}
