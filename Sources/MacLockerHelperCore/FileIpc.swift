import Foundation
import CoreFoundation

/// 文件 IPC 服务端：轮询请求目录，处理 `request-<id>.json`，写 `response-<id>.json`。
/// 依赖注入 handler（daemon 生产路径接 HelperEngine，测试接假实现）。
public final class FileIpcServer {
    /// 轮询间隔（秒）。
    public static let pollInterval: TimeInterval = 0.25

    private let directory: String
    private let handler: @Sendable (FileIpcRequest) async -> FileIpcResponse
    private let log: DaemonFileLog
    private var pollingTask: Task<Void, Never>?

    public init(directory: String,
                handler: @escaping @Sendable (FileIpcRequest) async -> FileIpcResponse,
                log: DaemonFileLog = .shared) {
        self.directory = directory
        self.handler = handler
        self.log = log
    }

    /// 开始轮询（幂等）。
    public func start() {
        guard pollingTask == nil else { return }
        let dir = directory
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o777])
        pollingTask = Task.detached { [handler, log] in
            while !Task.isCancelled {
                await FileIpcServer.processPendingRequests(
                    directory: dir, handler: handler, log: log)
                try? await Task.sleep(nanoseconds: UInt64(FileIpcServer.pollInterval * 1_000_000_000))
            }
        }
    }

    /// 停止轮询。
    public func stop() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    /// 扫描并处理当前所有请求文件（公开供测试直接驱动一轮）。
    public static func processPendingRequests(
        directory: String,
        handler: @Sendable (FileIpcRequest) async -> FileIpcResponse,
        log: DaemonFileLog
    ) async {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { return }
        for entry in entries where entry.hasPrefix("request-") && entry.hasSuffix(".json") {
            let requestPath = (directory as NSString).appendingPathComponent(entry)
            guard let data = fm.contents(atPath: requestPath),
                  let request = try? JSONDecoder().decode(FileIpcRequest.self, from: data)
            else {
                // 损坏的请求文件移除，避免反复重试
                try? fm.removeItem(atPath: requestPath)
                continue
            }
            let response = await handler(request)
            let responsePath = (directory as NSString)
                .appendingPathComponent("response-\(request.id).json")
            if let responseData = try? JSONEncoder().encode(response) {
                try? responseData.write(
                    to: URL(fileURLWithPath: responsePath), options: .atomic)
            }
            try? fm.removeItem(atPath: requestPath)
            log.write("fileipc handled op=\(request.op.rawValue) id=\(request.id)")
        }
    }
}

/// 文件 IPC 客户端连接：实现 HelperXPCConnection（对上层 HelperClient 完全无感）。
/// 内部经 FileIpcProxy（本地实现 MacLockerHelperXPC）走文件通道。
public final class FileIpcConnection: HelperXPCConnection, @unchecked Sendable {
    private let directory: String
    private let replyTimeout: TimeInterval
    private let clock: () -> Date
    private let sleep: (TimeInterval) async -> Void

    public init(directory: String,
                replyTimeout: TimeInterval,
                clock: @escaping () -> Date = Date.init,
                sleep: @escaping (TimeInterval) async -> Void = {
                    try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
                }) {
        self.directory = directory
        self.replyTimeout = replyTimeout
        self.clock = clock
        self.sleep = sleep
    }

    public func withRemoteProxy<T>(
        _ body: @escaping (any MacLockerHelperXPC) async throws -> T
    ) async throws -> T {
        let proxy = FileIpcProxy(directory: directory, replyTimeout: replyTimeout,
                                 clock: clock, sleep: sleep)
        return try await body(proxy)
    }

    public func invalidate() {
        // 文件通道无连接态，无需清理。
    }
}

/// 本地代理：以 MacLockerHelperXPC 同款签名实现文件通道语义。
final class FileIpcProxy: NSObject, MacLockerHelperXPC {
    private let directory: String
    private let replyTimeout: TimeInterval
    private let clock: () -> Date
    private let sleep: (TimeInterval) async -> Void

    init(directory: String, replyTimeout: TimeInterval,
         clock: @escaping () -> Date, sleep: @escaping (TimeInterval) async -> Void) {
        self.directory = directory
        self.replyTimeout = replyTimeout
        self.clock = clock
        self.sleep = sleep
    }

    private func exchange(_ request: FileIpcRequest) async -> FileIpcResponse? {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let requestData = (try? JSONEncoder().encode(request)) ?? Data()
        let requestPath = (directory as NSString)
            .appendingPathComponent("request-\(request.id).json")
        let responsePath = (directory as NSString)
            .appendingPathComponent("response-\(request.id).json")
        guard fm.createFile(atPath: requestPath, contents: requestData) else {
            return nil
        }
        let deadline = clock().addingTimeInterval(replyTimeout)
        while clock() < deadline {
            if let data = fm.contents(atPath: responsePath),
               let response = try? JSONDecoder().decode(FileIpcResponse.self, from: data) {
                try? fm.removeItem(atPath: responsePath)
                return response
            }
            await sleep(0.1)
        }
        try? fm.removeItem(atPath: requestPath)
        return nil
    }

    func probeDevices(
        _ request: XPCProbeRequest, reply: @escaping (XPCProbeResult) -> Void
    ) {
        Task {
            var fileRequest = FileIpcRequest(id: UUID().uuidString, op: .probe)
            fileRequest.devicePaths = request.devicePaths
            if let response = await self.exchange(fileRequest) {
                reply(XPCProbeResult(items: (response.probeItems ?? []).map {
                    XPCProbeItem(devicePath: $0.devicePath,
                                 hasBitLockerSignature: $0.hasBitLockerSignature,
                                 errorMessage: $0.errorMessage)
                }))
            } else {
                reply(XPCProbeResult(items: request.devicePaths.map {
                    XPCProbeItem(devicePath: $0, hasBitLockerSignature: false,
                                 errorMessage: "特权 Helper 响应超时")
                }))
            }
        }
    }

    func mount(
        _ request: XPCMountRequest, reply: @escaping (XPCMountResponse) -> Void
    ) {
        Task {
            var fileRequest = FileIpcRequest(id: UUID().uuidString, op: .mount)
            fileRequest.devicePath = request.devicePath
            fileRequest.readOnly = request.readOnly
            fileRequest.labelHint = request.labelHint
            fileRequest.bsdName = request.bsdName
            switch request.credentials.kind {
            case .userPassword: fileRequest.password = request.credentials.secret
            case .recoveryKey: fileRequest.recoveryKey = request.credentials.secret
            }
            if let response = await self.exchange(fileRequest) {
                reply(XPCMountResponse(ok: response.mountOk ?? false,
                                       mountPoint: response.mountPoint,
                                       dislockerPID: response.pid,
                                       errorMessage: response.errorMessage))
            } else {
                reply(XPCMountResponse(ok: false, mountPoint: nil, dislockerPID: nil,
                                       errorMessage: "特权 Helper 响应超时"))
            }
        }
    }

    func attachNTFS(
        _ dislockerFilePath: String, readOnly: Bool,
        reply: @escaping (XPCMountResponse) -> Void
    ) {
        Task {
            var fileRequest = FileIpcRequest(id: UUID().uuidString, op: .attachNTFS)
            fileRequest.dislockerFilePath = dislockerFilePath
            fileRequest.readOnly = readOnly
            if let response = await self.exchange(fileRequest) {
                reply(XPCMountResponse(ok: response.mountOk ?? false,
                                       mountPoint: response.mountPoint,
                                       dislockerPID: response.pid,
                                       errorMessage: response.errorMessage))
            } else {
                reply(XPCMountResponse(ok: false, mountPoint: nil, dislockerPID: nil,
                                       errorMessage: "特权 Helper 响应超时"))
            }
        }
    }

    func unmount(
        _ mountPoint: String, reply: @escaping (XPCMountResponse) -> Void
    ) {
        Task {
            var fileRequest = FileIpcRequest(id: UUID().uuidString, op: .unmount)
            fileRequest.mountPoint = mountPoint
            if let response = await self.exchange(fileRequest) {
                reply(XPCMountResponse(ok: response.mountOk ?? false,
                                       mountPoint: response.mountPoint,
                                       dislockerPID: response.pid,
                                       errorMessage: response.errorMessage))
            } else {
                reply(XPCMountResponse(ok: false, mountPoint: nil, dislockerPID: nil,
                                       errorMessage: "特权 Helper 响应超时"))
            }
        }
    }

    func activeMounts(reply: @escaping (NSArray) -> Void) {
        Task {
            let fileRequest = FileIpcRequest(id: UUID().uuidString, op: .activeMounts)
            if let response = await self.exchange(fileRequest) {
                let statuses = (response.activeMounts ?? []).map {
                    XPCMountStatus(mountPoint: $0.mountPoint, devicePath: $0.devicePath,
                                   pid: $0.pid, readOnly: $0.readOnly)
                }
                reply(NSArray(array: statuses))
            } else {
                reply(NSArray())
            }
        }
    }

    func helperVersion(reply: @escaping (String) -> Void) {
        Task {
            let fileRequest = FileIpcRequest(id: UUID().uuidString, op: .helperVersion)
            if let response = await self.exchange(fileRequest), let version = response.version {
                reply(version)
            } else {
                reply("")
            }
        }
    }
}
