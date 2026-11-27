import Foundation
import MacLockerHelperCore

// MacLocker 特权守护进程入口。
// 正式 launchd 监听与 --self-test 由 T2.4 实现；当前为可构建占位。

let arguments = CommandLine.arguments

if arguments.contains("--version") {
    print("MacLockerHelper \(HelperCoreInfo.version)")
    exit(0)
}

fputs("MacLockerHelper: 特权守护进程，请通过 MacLocker.app 安装并管理。\n", stderr)
exit(2)
