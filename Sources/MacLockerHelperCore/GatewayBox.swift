import Foundation

/// 可热替换的网关容器：注册状态变化时切换 Helper/降级通道，
/// 持有方（DeviceScanner、DeviceListModel 等）无需重建引用。
/// 全部 PrivilegedGateway 调用转发到当前内部网关；swap 线程安全。
public final class GatewayBox: PrivilegedGateway, @unchecked Sendable {
    private let lock = NSLock()
    private var inner: any PrivilegedGateway

    public init(initial: any PrivilegedGateway) {
        self.inner = initial
    }

    /// 替换内部网关（如注册成功后从降级通道切到 Helper 通道）。
    public func swap(_ gateway: any PrivilegedGateway) {
        lock.withLock { inner = gateway }
    }

    private func current() -> any PrivilegedGateway {
        lock.withLock { inner }
    }

    // MARK: - PrivilegedGateway

    public var modeDescription: String {
        current().modeDescription
    }

    public func probe(devicePaths: [String]) async -> [GatewayProbeItem] {
        await current().probe(devicePaths: devicePaths)
    }

    public func mount(request: GatewayMountRequest) async -> GatewayMountOutcome {
        await current().mount(request: request)
    }

    public func unmount(mountPoint: String) async -> GatewayMountOutcome {
        await current().unmount(mountPoint: mountPoint)
    }

    public func attachNTFS(
        dislockerFilePath: String, readOnly: Bool
    ) async -> GatewayMountOutcome {
        await current().attachNTFS(
            dislockerFilePath: dislockerFilePath, readOnly: readOnly)
    }

    public func activeMounts() async -> [GatewayMountStatus] {
        await current().activeMounts()
    }
}
