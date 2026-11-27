import Foundation
import Testing
@testable import MacLockerHelperCore

/// T2.4：挂载注册表 —— Helper 侧活跃挂载台账（线程安全）。
@Suite
struct MountRegistryTests {
    private func record(
        mountPoint: String, pid: Int32 = 100, readOnly: Bool = false
    ) -> MountRecord {
        MountRecord(
            mountPoint: mountPoint, devicePath: "/dev/disk9s9",
            pid: pid, readOnly: readOnly)
    }

    @Test("add 后 records 按添加顺序返回")
    func addPreservesInsertionOrder() {
        let registry = MountRegistry()
        registry.add(record(mountPoint: "/Volumes/A"))
        registry.add(record(mountPoint: "/Volumes/B"))
        registry.add(record(mountPoint: "/Volumes/C"))

        let points = registry.records().map(\.mountPoint)
        #expect(points == ["/Volumes/A", "/Volumes/B", "/Volumes/C"])
    }

    @Test("MountRecord 字段逐项相等")
    func recordEquality() {
        let a = MountRecord(
            mountPoint: "/Volumes/X", devicePath: "/dev/disk1s1",
            pid: 7, readOnly: true)
        let b = MountRecord(
            mountPoint: "/Volumes/X", devicePath: "/dev/disk1s1",
            pid: 7, readOnly: true)
        let c = MountRecord(
            mountPoint: "/Volumes/X", devicePath: "/dev/disk1s1",
            pid: 7, readOnly: false)
        #expect(a == b)
        #expect(a != c)
    }

    @Test("remove 命中返回 true 且移除；未命中返回 false")
    func removeHitAndMiss() {
        let registry = MountRegistry()
        registry.add(record(mountPoint: "/Volumes/A"))

        #expect(registry.remove(mountPoint: "/Volumes/A") == true)
        #expect(registry.records().isEmpty)
        #expect(registry.remove(mountPoint: "/Volumes/A") == false)
    }

    @Test("takenMountPoints 与 records 一致")
    func takenMountPointsConsistency() {
        let registry = MountRegistry()
        registry.add(record(mountPoint: "/Volumes/A"))
        registry.add(record(mountPoint: "/Volumes/B"))

        #expect(registry.takenMountPoints() == ["/Volumes/A", "/Volumes/B"])

        registry.remove(mountPoint: "/Volumes/A")
        #expect(registry.takenMountPoints() == ["/Volumes/B"])
    }

    @Test("record(at:) 命中返回记录，未命中返回 nil")
    func recordAtHitAndMiss() {
        let registry = MountRegistry()
        registry.add(record(mountPoint: "/Volumes/A", pid: 42, readOnly: true))

        let hit = registry.record(at: "/Volumes/A")
        #expect(hit?.pid == 42)
        #expect(hit?.readOnly == true)
        #expect(registry.record(at: "/Volumes/nope") == nil)
    }

    @Test("并发 add/remove 后数据一致（4 队列 × 100 次）")
    func concurrentAddRemoveConsistency() throws {
        let registry = MountRegistry()
        let total = 100
        let queues = 4
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "maclocker-test-concurrent", attributes: .concurrent)

        for q in 0..<queues {
            group.enter()
            queue.async {
                for i in 0..<total {
                    let point = "/Volumes/q\(q)-i\(i)"
                    registry.add(record(mountPoint: point, pid: Int32(q * total + i)))
                    if i % 2 == 0 {
                        registry.remove(mountPoint: point)
                    }
                }
                group.leave()
            }
        }
        group.wait()

        let records = registry.records()
        // 每队列留 i 为奇数的 50 条 → 共 200 条
        #expect(records.count == queues * (total / 2))
        // mountPoint 无重复
        let points = records.map(\.mountPoint)
        #expect(Set(points).count == points.count)
        // 留下的恰为各队列奇数下标
        for q in 0..<queues {
            for i in 0..<total {
                let point = "/Volumes/q\(q)-i\(i)"
                let shouldExist = (i % 2 == 1)
                #expect((registry.record(at: point) != nil) == shouldExist)
            }
        }
        #expect(Set(registry.takenMountPoints()) == Set(points))
    }
}
