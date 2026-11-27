import Foundation
import MacLockerCore
import MacLockerHelperCore
import Security

// MARK: - 连接校验门（launchd daemon 生产路径，不经单测覆盖；见 T2.4 报告）

/// 校验 XPC 客户端签名：pid → SecCode → identifier 白名单 + SecRequirement 合法性。
final class ConnectionGate: NSObject, NSXPCListenerDelegate {
    private let configuration: HelperConfiguration

    init(configuration: HelperConfiguration) {
        self.configuration = configuration
        super.init()
    }

    func listener(
        _ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard validate(connection: newConnection) else {
            newConnection.invalidate()
            return false
        }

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

    private func validate(connection: NSXPCConnection) -> Bool {
        let pid = connection.processIdentifier
        guard pid > 0 else { return false }

        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
            let code
        else { return false }

        // identifier 白名单（动态 code → static code 后取签名信息）
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
            let staticCode
        else { return false }
        var info: CFDictionary?
        guard
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let info,
            let identifier = (info as? [String: Any])?[kSecCodeInfoIdentifier as String]
                as? String,
            identifier == "com.alanwang.MacLocker"
        else { return false }

        // SecRequirement 校验（生产 requirement；本地调试可经环境变量覆盖）
        var requirement: SecRequirement?
        guard
            SecRequirementCreateWithString(
                configuration.connectionCodeRequirement as CFString, [], &requirement)
                == errSecSuccess,
            let requirement
        else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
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
let listener = NSXPCListener(machServiceName: HelperCoreInfo.helperMachServiceName)
listener.delegate = ConnectionGate(configuration: .production())
listener.resume()
dispatchMain()
