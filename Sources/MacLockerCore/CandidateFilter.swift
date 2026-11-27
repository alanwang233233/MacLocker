/// 从解析出的分区清单中筛选 BitLocker 解码候选。
/// BitLocker 卷常被 diskutil 误判为 "exfat" / "Microsoft Basic Data" / "Windows_NTFS"，
/// 因此排除集只针对确定与 BitLocker 无关的 Apple/Linux/元数据类型。
public enum CandidateFilter {
    public static func bitLockerCandidates(_ parts: [CandidatePartition]) -> [CandidatePartition] {
        parts.filter { part in
            guard !part.isWholeDisk else { return false }
            guard part.sizeBytes >= minimumCandidateBytes else { return false }

            let hint = part.partitionTypeHint.lowercased()
            if hint.isEmpty { return true }
            if hint.hasPrefix("apple_") { return false }
            if hint == "apfs" || hint == "efi" { return false }
            if hint.contains("recovery") || hint.contains("swap") { return false }
            if hint.hasPrefix("linux ") { return false }
            return true
        }
    }

    private static let minimumCandidateBytes: Int64 = 33_554_432 // 32 MiB
}
