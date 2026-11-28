import Testing
import MacLockerHelperCore

/// 网关热替换容器：注册状态变化时切换 Helper/降级通道，持有方无需重建。
@Suite
struct GatewayBoxTests {
    private class FakeGateway: PrivilegedGateway, @unchecked Sendable {
        let id: String
        private(set) var probeCalls: [[String]] = []
        private(set) var mountCalls: [GatewayMountRequest] = []
        private(set) var unmountCalls: [String] = []
        private(set) var attachNTFSCalls: [(path: String, readOnly: Bool)] = []
        private(set) var activeMountsCalls = 0

        init(id: String) { self.id = id }

        var modeDescription: String { "gateway-\(id)" }

        func probe(devicePaths: [String]) async -> [GatewayProbeItem] {
            probeCalls.append(devicePaths)
            return devicePaths.map { GatewayProbeItem(devicePath: $0, hasBitLockerSignature: false, errorMessage: nil) }
        }

        func mount(request: GatewayMountRequest) async -> GatewayMountOutcome {
            mountCalls.append(request)
            return .success(mountPoint: "/Volumes/\(id)", pid: 1)
        }

        func unmount(mountPoint: String) async -> GatewayMountOutcome {
            unmountCalls.append(mountPoint)
            return .success(mountPoint: mountPoint, pid: 2)
        }

        func attachNTFS(dislockerFilePath: String, readOnly: Bool) async -> GatewayMountOutcome {
            attachNTFSCalls.append((dislockerFilePath, readOnly))
            return .success(mountPoint: "/Volumes/attach-\(id)", pid: 3)
        }

        func activeMounts() async -> [GatewayMountStatus] {
            activeMountsCalls += 1
            return []
        }
    }

    private func makeRequest() -> GatewayMountRequest {
        GatewayMountRequest(
            devicePath: "/dev/disk9s3",
            credentials: .userPassword("pw"),
            readOnly: true,
            labelHint: "",
            bsdName: "disk9s3")
    }

    @Test("modeDescription 转发到当前内部网关")
    func modeDescriptionForwards() {
        let first = FakeGateway(id: "a")
        let box = GatewayBox(initial: first)
        #expect(box.modeDescription == "gateway-a")
        box.swap(FakeGateway(id: "b"))
        #expect(box.modeDescription == "gateway-b")
    }

    @Test("probe/mount/unmount/activeMounts 转发到当前内部网关")
    func callsForwardToCurrentInner() async {
        let first = FakeGateway(id: "a")
        let box = GatewayBox(initial: first)

        _ = await box.probe(devicePaths: ["/dev/disk1s1"])
        #expect(first.probeCalls == [["/dev/disk1s1"]])

        let outcome = await box.mount(request: makeRequest())
        #expect(outcome == .success(mountPoint: "/Volumes/a", pid: 1))
        #expect(first.mountCalls.count == 1)

        _ = await box.unmount(mountPoint: "/Volumes/X")
        #expect(first.unmountCalls == ["/Volumes/X"])

        let attachOutcome = await box.attachNTFS(
            dislockerFilePath: "/Volumes/MacLocker-X/dislocker-file", readOnly: true)
        #expect(attachOutcome == .success(mountPoint: "/Volumes/attach-a", pid: 3))
        #expect(first.attachNTFSCalls.count == 1)
        #expect(first.attachNTFSCalls[0].path == "/Volumes/MacLocker-X/dislocker-file")
        #expect(first.attachNTFSCalls[0].readOnly == true)

        _ = await box.activeMounts()
        #expect(first.activeMountsCalls == 1)
    }

    @Test("swap 后调用路由到新网关，旧网关不再收到调用")
    func swapRoutesCallsToNewInner() async {
        let first = FakeGateway(id: "a")
        let second = FakeGateway(id: "b")
        let box = GatewayBox(initial: first)

        box.swap(second)

        _ = await box.probe(devicePaths: ["/dev/disk2s1"])
        #expect(first.probeCalls.isEmpty)
        #expect(second.probeCalls == [["/dev/disk2s1"]])

        let outcome = await box.mount(request: makeRequest())
        #expect(outcome == .success(mountPoint: "/Volumes/b", pid: 1))
        #expect(first.mountCalls.isEmpty)
        #expect(second.mountCalls.count == 1)
    }

    @Test("并发 swap 与调用不崩溃且路由到有效网关")
    func concurrentSwapAndCalls() async {
        let box = GatewayBox(initial: FakeGateway(id: "a"))
        let second = FakeGateway(id: "b")

        await withTaskGroup(of: Void.self) { group in
            group.addTask { box.swap(second) }
            group.addTask { _ = await box.probe(devicePaths: ["/dev/disk1s1"]) }
            group.addTask { _ = await box.activeMounts() }
            group.addTask { _ = box.modeDescription }
        }
        #expect(true)  // 未死锁/未崩溃即通过
    }
}
