// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacLocker",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        // 纯逻辑层：plist 解析、魔数探测、命令构建、挂载点规划
        .target(name: "MacLockerCore"),
        // Helper 共享层：XPC 消息、扇区读取、进程管理、网关
        .target(name: "MacLockerHelperCore", dependencies: ["MacLockerCore"]),
        // SwiftUI 主程序
        .executableTarget(
            name: "MacLockerApp",
            dependencies: ["MacLockerCore", "MacLockerHelperCore"]
        ),
        // 特权守护进程（launchd daemon）
        .executableTarget(
            name: "MacLockerHelper",
            dependencies: ["MacLockerCore", "MacLockerHelperCore"]
        ),
        .testTarget(name: "MacLockerCoreTests", dependencies: ["MacLockerCore"]),
        .testTarget(name: "MacLockerHelperCoreTests", dependencies: ["MacLockerHelperCore", "MacLockerCore"]),
        .testTarget(name: "E2ETests", dependencies: ["MacLockerCore", "MacLockerHelperCore", "MacLockerApp"]),
    ]
)
