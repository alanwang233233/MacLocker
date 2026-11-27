import Foundation

/// 从 `diskutil list -plist` 输出中提取的单个分区条目。
/// 只承载分区（不承载整盘 dict），因此 `isWholeDisk` 恒为 false。
public struct CandidatePartition: Codable, Hashable, Identifiable {
    public var id: String { bsdName }
    public let bsdName: String
    public let devicePath: String
    public let sizeBytes: Int64
    /// diskutil 的分区类型原始串。真实输出把类型放在 `Content`，`PartitionType` 是旧 key，缺失时逐级回退，两者都没有给 ""。
    public let partitionTypeHint: String
    public let volumeName: String
    /// 本类型只承载分区条目，解析器恒填 false。
    public let isWholeDisk: Bool
    /// 取所属盘的 `Internal`；macOS 新版输出用 `OSInternal` 代替该 key，故作为回退，两者都缺给 false。
    public let isInternal: Bool
    /// 取所属盘的 `Removable`，缺失给 false。
    public let isRemovable: Bool
}

public enum DiskUtilParser {
    public enum ParseError: Error, Equatable {
        case malformedData
        case missingRootDictionary
    }

    public static func parseListPlist(_ data: Data) throws -> [CandidatePartition] {
        let root: Any
        do {
            root = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw ParseError.malformedData
        }
        guard let rootDict = root as? [String: Any],
              let disks = rootDict["AllDisksAndPartitions"] as? [[String: Any]] else {
            throw ParseError.missingRootDictionary
        }
        return disks.flatMap { disk -> [CandidatePartition] in
            let internalFlag = (disk["Internal"] as? Bool) ?? (disk["OSInternal"] as? Bool) ?? false
            let removableFlag = (disk["Removable"] as? Bool) ?? false
            let partitions = (disk["Partitions"] as? [[String: Any]]) ?? []
            return partitions.map { part in
                let bsdName = (part["DeviceIdentifier"] as? String) ?? ""
                return CandidatePartition(
                    bsdName: bsdName,
                    devicePath: "/dev/\(bsdName)",
                    sizeBytes: (part["Size"] as? NSNumber)?.int64Value ?? 0,
                    partitionTypeHint: (part["PartitionType"] as? String)
                        ?? (part["Content"] as? String)
                        ?? "",
                    volumeName: (part["VolumeName"] as? String) ?? "",
                    isWholeDisk: false,
                    isInternal: internalFlag,
                    isRemovable: removableFlag
                )
            }
        }
    }
}
