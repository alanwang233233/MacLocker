import Foundation

public enum MountState: Equatable, Hashable {
    case notDecrypted
    case alreadyMounted(mountPoint: String)
}

public struct BitLockerDevice: Identifiable, Hashable {
    public var id: String { partition.bsdName }
    public let partition: CandidatePartition
    public let state: MountState

    public init(partition: CandidatePartition, state: MountState) {
        self.partition = partition
        self.state = state
    }
}

public enum DeviceCatalog {
    /// 聚合探测结果与 helper 挂载状态，产出待展示的 BitLocker 设备列表。
    /// - probeResults 缺失或为 false 的候选一律滤除。
    /// - mountedPoints 中路径包含 bsdName 的视为已挂载，多个命中取字典序最小。
    /// - 输出按 bsdName 的自然磁盘序排序（盘号数值 → 分区号数值，非字符串序）。
    public static func assemble(
        candidates: [CandidatePartition],
        probeResults: [String: Bool],
        mountedPoints: Set<String>
    ) -> [BitLockerDevice] {
        candidates
            .filter { probeResults[$0.bsdName] == true }
            .map { candidate in
                let hit = mountedPoints
                    .filter { $0.contains(candidate.bsdName) }
                    .min()
                let state: MountState
                if let mountPoint = hit {
                    state = .alreadyMounted(mountPoint: mountPoint)
                } else {
                    state = .notDecrypted
                }
                return BitLockerDevice(partition: candidate, state: state)
            }
            .sorted { naturalDiskOrder($0.partition.bsdName, $1.partition.bsdName) }
    }

    /// 自然磁盘序：disk<盘号>s<分区号>，两段均按数值比较。
    private static func naturalDiskOrder(_ lhs: String, _ rhs: String) -> Bool {
        numericKey(lhs) < numericKey(rhs)
    }

    private static func numericKey(_ bsdName: String) -> (Int, Int) {
        let parts = bsdName.split(whereSeparator: { !$0.isNumber })
        let diskNumber = Int(parts.first ?? "") ?? 0
        let partitionNumber = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        return (diskNumber, partitionNumber)
    }
}
