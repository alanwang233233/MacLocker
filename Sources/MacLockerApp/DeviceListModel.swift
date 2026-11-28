import Foundation
import MacLockerCore

/// 设备列表视图模型。全部 IO 经 DeviceScanner / PrivilegedGateway，自身不做任何 IO；
/// 状态发布收敛在 MainActor，保证 UI 线程安全。
@MainActor
public final class DeviceListModel: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case scanning
        case loaded
        case failed(String)
    }

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var devices: [BitLockerDevice] = []
    public let scanner: DeviceScanner

    public init(scanner: DeviceScanner) {
        self.scanner = scanner
    }

    /// 刷新设备列表。成功 → .loaded（即使空列表）；失败 → .failed(用户可读文案)，
    /// 此时 devices 保留上次结果。
    public func refresh() async {
        phase = .scanning
        do {
            devices = try await scanner.scan()
            phase = .loaded
        } catch {
            phase = .failed(Self.userMessage(for: error))
        }
    }

    /// 点击「解密」前查询：设备是否已处于挂载状态。
    public func isMounted(_ device: BitLockerDevice) -> Bool {
        if case .alreadyMounted = device.state { return true }
        return false
    }

    private static func userMessage(for error: Error) -> String {
        let reason: String
        if let scanError = error as? ScanError {
            switch scanError {
            case .diskUtilFailed: reason = "diskutil 执行失败，无法获取磁盘列表"
            case .parseFailed: reason = "无法解析磁盘列表数据"
            case .probeFailed(let message): reason = "探测失败：\(message)（特权助手无响应？点击「重新检查依赖」后重试）"
            }
        } else {
            reason = "未知错误"
        }
        return "扫描失败：\(reason)"
    }
}
