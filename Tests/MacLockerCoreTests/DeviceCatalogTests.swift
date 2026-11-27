import Testing
@testable import MacLockerCore

@Suite
struct DeviceCatalogTests {

    // MARK: - 构造辅助

    private func partition(_ bsdName: String) -> CandidatePartition {
        CandidatePartition(
            bsdName: bsdName,
            devicePath: "/dev/\(bsdName)",
            sizeBytes: 0,
            partitionTypeHint: "Microsoft Basic Data",
            volumeName: "",
            isWholeDisk: false,
            isInternal: true,
            isRemovable: false
        )
    }

    // MARK: - probe 过滤

    @Test("probe false 与缺失 key 的候选被滤掉，true 保留")
    func probeFiltering() {
        let candidates = [partition("disk1s1"), partition("disk1s2"), partition("disk1s3")]
        let devices = DeviceCatalog.assemble(
            candidates: candidates,
            probeResults: ["disk1s1": true, "disk1s2": false],
            mountedPoints: []
        )
        #expect(devices.map(\.partition.bsdName) == ["disk1s1"])
    }

    @Test("空输入返回空数组")
    func emptyInput() {
        let devices = DeviceCatalog.assemble(
            candidates: [], probeResults: [:], mountedPoints: []
        )
        #expect(devices.isEmpty)
    }

    // MARK: - 挂载状态

    @Test("挂载点路径含 bsdName → alreadyMounted(该挂载点)")
    func mountHit() {
        let devices = DeviceCatalog.assemble(
            candidates: [partition("disk9s4")],
            probeResults: ["disk9s4": true],
            mountedPoints: ["/Volumes/MacLocker-disk9s4"]
        )
        #expect(devices.count == 1)
        #expect(devices[0].state == .alreadyMounted(mountPoint: "/Volumes/MacLocker-disk9s4"))
    }

    @Test("挂载点路径不含 bsdName → notDecrypted")
    func mountMiss() {
        let devices = DeviceCatalog.assemble(
            candidates: [partition("disk9s4")],
            probeResults: ["disk9s4": true],
            mountedPoints: ["/Volumes/OtherVolume"]
        )
        #expect(devices.count == 1)
        #expect(devices[0].state == .notDecrypted)
    }

    @Test("多个挂载点同时命中 → 取字典序最小")
    func multipleMountHitsPickLexicographicallySmallest() {
        let devices = DeviceCatalog.assemble(
            candidates: [partition("disk9s4")],
            probeResults: ["disk9s4": true],
            mountedPoints: [
                "/Volumes/Z-disk9s4",
                "/Volumes/A-disk9s4",
                "/Volumes/M-disk9s4",
            ]
        )
        #expect(devices.count == 1)
        #expect(devices[0].state == .alreadyMounted(mountPoint: "/Volumes/A-disk9s4"))
    }

    // MARK: - 排序

    @Test("跨盘号按数值排序：disk10s1 排在 disk9s4 之后")
    func crossDiskNumericOrder() {
        let candidates = [partition("disk10s1"), partition("disk9s4")]
        let devices = DeviceCatalog.assemble(
            candidates: candidates,
            probeResults: ["disk9s4": true, "disk10s1": true],
            mountedPoints: []
        )
        #expect(devices.map(\.partition.bsdName) == ["disk9s4", "disk10s1"])
    }

    @Test("同盘跨分区号按数值排序：disk9s1 < disk9s3")
    func sameDiskPartitionNumericOrder() {
        let candidates = [partition("disk9s3"), partition("disk9s1")]
        let devices = DeviceCatalog.assemble(
            candidates: candidates,
            probeResults: ["disk9s1": true, "disk9s3": true],
            mountedPoints: []
        )
        #expect(devices.map(\.partition.bsdName) == ["disk9s1", "disk9s3"])
    }

    @Test("id 取 partition.bsdName")
    func identityUsesBsdName() {
        let devices = DeviceCatalog.assemble(
            candidates: [partition("disk2s1")],
            probeResults: ["disk2s1": true],
            mountedPoints: []
        )
        #expect(devices[0].id == "disk2s1")
    }
}
