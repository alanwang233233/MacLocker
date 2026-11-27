/// MacLockerHelperCore —— XPC 消息与 Helper 共享逻辑。
/// 占位文件：由 TDD 任务逐步替换。
public enum HelperCoreInfo {
    public static let version = "0.1.0"

    /// Helper 的 mach service 名称（与 Info.plist 中 SMPrivilegedExecutables 键一致）。
    public static let helperMachServiceName = "com.alanwang.MacLocker.helper"
}
