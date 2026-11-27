import CoreFoundation
import DiskArbitration

// MARK: - 协议

/// 磁盘出现监听抽象。参数为整盘 bsd 名（"disk9"）。
public protocol DiskAppearanceWatching: AnyObject {
    var onDiskAppeared: ((String) -> Void)? { get set }
    func start()
    func stop()
}

// MARK: - DiskArbitration 薄壳

/// DiskArbitration 薄壳：注册整盘出现回调并转发给 onDiskAppeared。
/// 不可单测（IOKit 回调）；所有业务逻辑下沉 NewDiskCoordinator。
public final class DiskArbitrationWatcher: DiskAppearanceWatching {
    private let queue = DispatchQueue(label: "com.alanwang.MacLocker.DiskArbitrationWatcher")
    private var session: DASession?
    private var registered = false

    public init() {}

    public var onDiskAppeared: ((String) -> Void)?

    public func start() {
        queue.sync {
            guard !registered else { return }   // 幂等：重复 start 无副作用
            let session = DASessionCreate(kCFAllocatorDefault)
            guard let session else { return }
            DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            self.session = session
            registered = true
            DARegisterDiskAppearedCallback(
                session,
                nil as CFDictionary?,
                { disk, context in
                    guard let context else { return }
                    let watcher = Unmanaged<DiskArbitrationWatcher>
                        .fromOpaque(context).takeUnretainedValue()
                    watcher.handleAppeared(disk: disk)
                },
                Unmanaged.passUnretained(self).toOpaque())
        }
    }

    public func stop() {
        queue.sync {
            guard registered, let session else { return }
            // 回调随 session 生命周期生效：unschedule + 释放引用即停止转发
            //（DAUnregisterCallback 的 callback 参数是 C 无类型指针，此处无需强转）。
            DASessionUnscheduleFromRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            self.session = nil
            registered = false
        }
    }

    /// 取整盘 BSD 名；仅 ^disk\d+$ 形态转发（分区名 disk9s4 不触发）。
    private func handleAppeared(disk: DADisk) {
        guard let description = DADiskCopyDescription(disk) as? [CFString: Any],
              let bsdName = description[kDADiskDescriptionMediaBSDNameKey] as? String,
              bsdName.matchesWholeDiskPattern else { return }
        onDiskAppeared?(bsdName)
    }
}

extension String {
    /// 是否为整盘名：^disk\d+$。
    var matchesWholeDiskPattern: Bool {
        guard hasPrefix("disk"), count > "disk".count else { return false }
        return dropFirst("disk".count).allSatisfy(\.isNumber)
    }
}
