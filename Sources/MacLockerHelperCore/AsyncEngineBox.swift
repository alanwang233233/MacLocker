import Foundation
import MacLockerCore

/// 引擎异步代理：把 HelperEngine 的同步实现派发到专用串行队列执行。
/// 动机：XPC 导出对象的方法在连接的消息队列上同步执行——mount/probe 等
/// 秒级操作会阻塞队列，导致 listener 停止接受新连接（accept 停滞）、
/// 后续调用排队超时。经此代理，XPC 队列立即返回，引擎工作后台串行执行
/// （串行 = root 操作互斥，安全）。
public final class AsyncEngineBox: NSObject, MacLockerHelperXPC {
    private let engine: HelperEngine
    private let workQueue: DispatchQueue
    /// 操作计时日志。
    private let log = DaemonFileLog.shared

    public init(engine: HelperEngine) {
        self.engine = engine
        self.workQueue = DispatchQueue(label: "com.alanwang.MacLocker.helper.engine",
                                       qos: .userInitiated)
        super.init()
    }

    public func probeDevices(
        _ request: XPCProbeRequest, reply: @escaping (XPCProbeResult) -> Void
    ) {
        workQueue.async { [engine, log] in
            let start = Date()
            engine.probeDevices(request) { result in
                log.write("probeDevices done in \(Int(-start.timeIntervalSinceNow))s")
                reply(result)
            }
        }
    }

    public func mount(
        _ request: XPCMountRequest, reply: @escaping (XPCMountResponse) -> Void
    ) {
        workQueue.async { [engine, log] in
            let start = Date()
            engine.mount(request) { response in
                log.write("mount done in \(Int(-start.timeIntervalSinceNow))s ok=\(response.ok)")
                reply(response)
            }
        }
    }

    public func unmount(
        _ mountPoint: String, reply: @escaping (XPCMountResponse) -> Void
    ) {
        workQueue.async { [engine, log] in
            let start = Date()
            engine.unmount(mountPoint) { response in
                log.write("unmount done in \(Int(-start.timeIntervalSinceNow))s ok=\(response.ok)")
                reply(response)
            }
        }
    }

    public func attachNTFS(
        _ dislockerFilePath: String, readOnly: Bool,
        reply: @escaping (XPCMountResponse) -> Void
    ) {
        workQueue.async { [engine, log] in
            let start = Date()
            engine.attachNTFS(dislockerFilePath, readOnly: readOnly) { response in
                log.write("attachNTFS done in \(Int(-start.timeIntervalSinceNow))s ok=\(response.ok)")
                reply(response)
            }
        }
    }

    public func activeMounts(reply: @escaping (NSArray) -> Void) {
        workQueue.async { [engine] in engine.activeMounts(reply: reply) }
    }

    public func helperVersion(reply: @escaping (String) -> Void) {
        workQueue.async { [engine] in engine.helperVersion(reply: reply) }
    }
}
