import Foundation
import MacLockerCore
import MacLockerHelperCore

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

// launchd daemon 模式：文件 IPC 服务（BTM 托管端点不投递 NSXPCListener 连接，
// 故改用轮询文件通道——请求/响应均为 JSON，见 FileIpcTypes）。
DaemonFileLog.shared.write("daemon starting, file ipc at \(HelperService.ipcDirectoryPath)")
let engine = HelperEngine(
    configuration: .production(),
    sectorReader: FileSectorReader(),
    launcher: DislockerLauncher(
        spawner: PosixProcessSpawner(), observer: FileSystemMountObserver()),
    registry: MountRegistry(),
    mdutilRunner: FixedExecutableRunner(executablePath: "/usr/bin/mdutil"),
    umountRunner: FixedExecutableRunner(executablePath: "/sbin/umount"))

/// 引擎适配：文件请求 → XPC 消息类型 → 引擎同步调用 → 文件响应。
func handle(_ request: FileIpcRequest) async -> FileIpcResponse {
    var response = FileIpcResponse(id: request.id)
    let semaphore = DispatchSemaphore(value: 0)
    switch request.op {
    case .helperVersion:
        response.version = HelperCoreInfo.version
    case .probe:
        let probeRequest = XPCProbeRequest(devicePaths: request.devicePaths ?? [])
        engine.probeDevices(probeRequest) { result in
            response.probeItems = result.items.map {
                FileIpcProbeItem(devicePath: $0.devicePath,
                                 hasBitLockerSignature: $0.hasBitLockerSignature,
                                 errorMessage: $0.errorMessage)
            }
            semaphore.signal()
        }
        semaphore.wait()
    case .mount:
        guard let devicePath = request.devicePath else {
            response.mountOk = false
            response.errorMessage = "请求缺少 devicePath"
            break
        }
        let credentials: XPCCredentials
        if let recoveryKey = request.recoveryKey {
            credentials = XPCCredentials(kind: .recoveryKey, secret: recoveryKey)
        } else {
            credentials = XPCCredentials(kind: .userPassword, secret: request.password ?? "")
        }
        let mountRequest = XPCMountRequest(
            devicePath: devicePath, credentials: credentials,
            readOnly: request.readOnly ?? true,
            labelHint: request.labelHint ?? "", bsdName: request.bsdName ?? "")
        engine.mount(mountRequest) { result in
            response.mountOk = result.ok
            response.mountPoint = result.mountPoint
            response.pid = result.dislockerPID
            response.errorMessage = result.errorMessage
            semaphore.signal()
        }
        semaphore.wait()
    case .unmount:
        guard let mountPoint = request.mountPoint else {
            response.mountOk = false
            response.errorMessage = "请求缺少 mountPoint"
            break
        }
        engine.unmount(mountPoint) { result in
            response.mountOk = result.ok
            response.mountPoint = result.mountPoint
            response.pid = result.dislockerPID
            response.errorMessage = result.errorMessage
            semaphore.signal()
        }
        semaphore.wait()
    case .attachNTFS:
        guard let filePath = request.dislockerFilePath else {
            response.mountOk = false
            response.errorMessage = "请求缺少 dislockerFilePath"
            break
        }
        engine.attachNTFS(filePath, readOnly: request.readOnly ?? true) { result in
            response.mountOk = result.ok
            response.mountPoint = result.mountPoint
            response.pid = result.dislockerPID
            response.errorMessage = result.errorMessage
            semaphore.signal()
        }
        semaphore.wait()
    case .activeMounts:
        engine.activeMounts { statuses in
            response.activeMounts = (statuses as? [XPCMountStatus])?.map {
                FileIpcMountStatus(mountPoint: $0.mountPoint, devicePath: $0.devicePath,
                                   pid: $0.pid, readOnly: $0.readOnly)
            }
            semaphore.signal()
        }
        semaphore.wait()
    }
    return response
}

let fileIpcServer = FileIpcServer(directory: HelperService.ipcDirectoryPath,
                                  handler: handle)
fileIpcServer.start()
dispatchMain()
