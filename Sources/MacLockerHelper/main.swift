import Foundation
import MacLockerCore
import MacLockerHelperCore
import Security

// MARK: - 连接校验门（launchd daemon 生产路径，不经单测覆盖；见 T2.4 报告）

/// 校验 XPC 客户端签名：pid → SecCode → identifier 白名单 + SecRequirement 合法性。
final class ConnectionGate: NSObject, NSXPCListenerDelegate {
    private let configuration: HelperConfiguration
    /// 连接决策日志（文件：/Library/Logs/MacLocker/daemon.log，本机 os_log 不落存储）。
    private let log = DaemonFileLog.shared

    init(configuration: HelperConfiguration) {
        self.configuration = configuration
        super.init()
    }

    func listener(
        _ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard let reason = rejectionReason(connection: newConnection) else {
            log.write("connection accepted pid=\(newConnection.processIdentifier)")
            let interface = NSXPCInterface(with: MacLockerHelperXPC.self)
            // activeMounts 经 NSArray 通道回传自定义消息类，须显式扩白名单。
            // 该 API 的 Swift 签名收 Set<AnyHashable>，而类元类型无法直接入 Swift 集合，
            // 只能经 NSSet 桥接（此处强转确定性成功，非可空解包）。
            interface.setClasses(
                NSSet(array: [NSArray.self, XPCMountStatus.self]) as! Set<AnyHashable>,
                for: #selector(MacLockerHelperXPC.activeMounts(reply:)),
                argumentIndex: 0, ofReply: true)
            newConnection.exportedInterface = interface
            newConnection.exportedObject = HelperEngine(
                configuration: configuration,
                sectorReader: FileSectorReader(),
                launcher: DislockerLauncher(
                    spawner: PosixProcessSpawner(), observer: FileSystemMountObserver()),
                registry: MountRegistry())
            newConnection.resume()
            return true
        }
        log.write("connection rejected pid=\(newConnection.processIdentifier) reason=\(reason)")
        newConnection.invalidate()
        return false
    }

    /// 返回拒绝原因；nil = 通过。
    private func rejectionReason(connection: NSXPCConnection) -> String? {
        let pid = connection.processIdentifier
        guard pid > 0 else { return "no pid" }

        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
            let code
        else { return "SecCodeCopyGuestWithAttributes failed" }

        // identifier 白名单（动态 code → static code 后取签名信息）
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
            let staticCode
        else { return "SecCodeCopyStaticCode failed" }
        var info: CFDictionary?
        guard
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let info,
            let identifier = (info as? [String: Any])?[kSecCodeInfoIdentifier as String]
                as? String
        else { return "signing info unavailable" }
        guard identifier == "com.alanwang.MacLocker"
        else { return "identifier mismatch: \(identifier)" }

        // SecRequirement 校验（生产 requirement；本地调试可经环境变量覆盖）
        var requirement: SecRequirement?
        guard
            SecRequirementCreateWithString(
                configuration.connectionCodeRequirement as CFString, [], &requirement)
                == errSecSuccess,
            let requirement
        else { return "requirement parse failed" }
        let status = SecCodeCheckValidity(code, [], requirement)
        return status == errSecSuccess ? nil : "validity failed: \(status)"
    }
}

// MARK: - self-test JSON 输出（手工拼接；仅转义 \ 与 "）

private func jsonEscaped(_ string: String) -> String {
    string
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}

// MARK: - 入口

let arguments = CommandLine.arguments

if arguments.contains("--version") {
    print("MacLockerHelper \(HelperCoreInfo.version)")
    exit(0)
}

if let selfTestIndex = arguments.firstIndex(of: "--self-test") {
    // ArraySlice 保留绝对索引，包成 Array 以免索引/计数错位。
    let rest = Array(arguments[(selfTestIndex + 1)...])
    guard rest.first == "probe",
        let imageFlagIndex = rest.firstIndex(of: "--image"),
        imageFlagIndex + 1 < rest.count
    else {
        fputs("用法：MacLockerHelper --self-test probe --image <path>\n", stderr)
        exit(2)
    }
    let imagePath = rest[imageFlagIndex + 1]
    do {
        let sector = try FileSectorReader().readBootSector(path: imagePath)
        let hasSignature = BitLockerProbe.hasSignature(inSector: sector)
        print(
            "{\"image\":\"\(jsonEscaped(imagePath))\"," +
            "\"hasBitLockerSignature\":\(hasSignature)}")
        exit(0)
    } catch {
        print(
            "{\"image\":\"\(jsonEscaped(imagePath))\"," +
            "\"error\":\"\(jsonEscaped(String(describing: error)))\"}")
        exit(1)
    }
}

// launchd daemon 模式：mach service 监听 + 签名校验 + XPC 引擎导出
DaemonFileLog.shared.write("daemon starting, listening on \(HelperCoreInfo.helperMachServiceName)")
let listener = NSXPCListener(machServiceName: HelperCoreInfo.helperMachServiceName)
listener.delegate = ConnectionGate(configuration: .production())
listener.resume()
// 端点交接：BTM 托管端点不把连接投递给本监听器的 delegate（本机实测）。
// 因此把 listener.endpoint 归档到固定文件，客户端读取后直连本端口。
// 注意：若 check-in 失败（端口不存在），此处 SIGILL——launchd 会按需重启本进程，
// daemon.log 会留下崩溃前的最后一条日志，即可判定 check-in 状态。
do {
    let endpoint = listener.endpoint
    let data = try NSKeyedArchiver.archivedData(
        withRootObject: endpoint, requiringSecureCoding: true)
    try HelperEndpointStore.publishArchived(data, to: HelperEndpointStore.productionPath)
    DaemonFileLog.shared.write("endpoint published to \(HelperEndpointStore.productionPath)")
} catch {
    DaemonFileLog.shared.write("endpoint publish failed: \(error)")
}
dispatchMain()
