/// 「打开目录」目标解析：挂载 NTFS 后打开的应是 NTFS 卷目录，
/// 而非 dislocker-file 的解密视图。纯函数便于 TDD（NSWorkspace 调用
/// 留在 App 层，无法单测——此处只测映射决策）。
public enum OpenTargetResolver {
    /// 解密挂载点若已挂出 NTFS 卷（映射含该 key）→ 返回 NTFS 卷路径；
    /// 否则原样返回解密挂载点。
    public static func resolveOpenTarget(
        mountPoint: String, ntfsVolumeByMountPoint: [String: String]
    ) -> String {
        ntfsVolumeByMountPoint[mountPoint] ?? mountPoint
    }
}
