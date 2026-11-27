import Foundation

/// 一条活跃挂载的台账记录。
public struct MountRecord: Equatable {
    public let mountPoint: String
    public let devicePath: String
    public let pid: Int32
    public let readOnly: Bool

    public init(mountPoint: String, devicePath: String, pid: Int32, readOnly: Bool) {
        self.mountPoint = mountPoint
        self.devicePath = devicePath
        self.pid = pid
        self.readOnly = readOnly
    }
}

/// Helper 侧活跃挂载注册表：线程安全（NSLock 保护的有序数组）。
public final class MountRegistry {
    private let lock = NSLock()
    private var storage: [MountRecord] = []

    public init() {}

    public func add(_ record: MountRecord) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(record)
    }

    /// 按 mountPoint 移除；命中返回 true。
    @discardableResult
    public func remove(mountPoint: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0.mountPoint == mountPoint }) else {
            return false
        }
        storage.remove(at: index)
        return true
    }

    /// 按添加顺序返回全部记录。
    public func records() -> [MountRecord] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// 当前被占用的挂载点集合（供挂载点规划避让）。
    public func takenMountPoints() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(storage.map(\.mountPoint))
    }

    /// 查询指定挂载点的记录。
    public func record(at mountPoint: String) -> MountRecord? {
        lock.lock()
        defer { lock.unlock() }
        return storage.first { $0.mountPoint == mountPoint }
    }
}
