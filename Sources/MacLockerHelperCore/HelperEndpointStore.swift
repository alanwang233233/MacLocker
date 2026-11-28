import Foundation

/// XPC 端点文件交接：daemon 把 NSXPCListenerEndpoint 归档到固定路径，
/// 客户端读取后经 NSXPCConnection(remoteListenerEndpoint:) 直连。
/// 背景：BTM 托管端点不交付给 NSXPCListener(machServiceName:) 的 delegate
/// （本机 macOS 26 实测 delegate 永不回调），端点文件是确定性通道。
public enum HelperEndpointStore {
    /// 生产路径（root 可写、普通用户可读）。
    public static let productionPath = "/Library/Application Support/MacLocker/helper.endpoint"

    /// 归档端点到 path；父目录不存在则创建（0755）。文件权限 0644（全员可读）。
    public static func publish(_ endpoint: NSXPCListenerEndpoint, to path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: endpoint, requiringSecureCoding: true)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: path)
    }

    /// 从 path 读取端点；文件不存在 / 损坏 / 类型不符 → nil（不抛错）。
    public static func load(from path: String) -> NSXPCListenerEndpoint? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return nil
        }
        let unarchiver: NSKeyedUnarchiver
        do {
            unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        } catch {
            return nil
        }
        unarchiver.requiresSecureCoding = true
        defer { unarchiver.finishDecoding() }
        return unarchiver.decodeObject(of: NSXPCListenerEndpoint.self,
                                       forKey: NSKeyedArchiveRootObjectKey)
    }

    /// 写入已归档的端点数据（daemon 侧：先归档再写，避免归档失败与写盘耦合）。
    public static func publishArchived(_ data: Data, to path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: path)
    }
}
