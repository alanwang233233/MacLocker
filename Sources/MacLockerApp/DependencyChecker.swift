import Foundation

/// 三维度依赖检测结果：macFUSE、特权 helper 注册、dislocker 捆绑。
public struct DependencyReport: Equatable {
    public let macFUSEInstalled: Bool
    public let helperRegistered: Bool
    public let dislockerBundled: Bool
    public var allReady: Bool { macFUSEInstalled && helperRegistered && dislockerBundled }

    public init(macFUSEInstalled: Bool, helperRegistered: Bool, dislockerBundled: Bool) {
        self.macFUSEInstalled = macFUSEInstalled
        self.helperRegistered = helperRegistered
        self.dislockerBundled = dislockerBundled
    }
}

/// 应用启动前的依赖检查。全部外部依赖（文件系统、注册状态、路径）以闭包注入，测试零副作用。
public struct DependencyChecker {
    private let fileExists: (String) -> Bool
    private let helperRegistered: () -> Bool
    private let dislockerPathProvider: () -> String?

    /// macFUSE 判定路径，按序任一存在即视为已安装。
    private static let macFusePaths = [
        "/Library/Filesystems/macfuse.fs",
        "/usr/local/lib/libfuse.2.dylib",
        "/opt/homebrew/lib/libfuse.2.dylib",
    ]

    public init(
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        helperRegistered: @escaping () -> Bool,
        dislockerPathProvider: @escaping () -> String?
    ) {
        self.fileExists = fileExists
        self.helperRegistered = helperRegistered
        self.dislockerPathProvider = dislockerPathProvider
    }

    /// 生产构造：默认 fileExists，dislocker 取 App bundle 资源目录下 bin/dislocker。
    public static func production(helperRegistered: @escaping () -> Bool) -> DependencyChecker {
        DependencyChecker(
            helperRegistered: helperRegistered,
            dislockerPathProvider: {
                Bundle.main.resourceURL?
                    .appendingPathComponent("bin/dislocker")
                    .path
            })
    }

    public func check() -> DependencyReport {
        let macFuse = Self.macFusePaths.contains { fileExists($0) }
        let registered = helperRegistered()
        let dislockerBundled: Bool = {
            guard let path = dislockerPathProvider() else { return false }
            return fileExists(path)
        }()
        return DependencyReport(
            macFUSEInstalled: macFuse,
            helperRegistered: registered,
            dislockerBundled: dislockerBundled)
    }
}
