import Testing
import Foundation
import MacLockerHelperCore

/// 端点文件交接：daemon 归档 listener.endpoint → 客户端读取直连。
@Suite
struct HelperEndpointStoreTests {
    @Test("publish 后 load 能取回端点")
    func publishThenLoadRoundtrip() throws {
        let path = NSTemporaryDirectory() + "endpoint-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: path) }

        let listener = NSXPCListener()
        try HelperEndpointStore.publish(listener.endpoint, to: path)

        let loaded = try HelperEndpointStore.load(from: path)
        #expect(loaded != nil)
    }

    @Test("文件不存在 → load 返回 nil")
    func loadMissingFileReturnsNil() throws {
        let path = NSTemporaryDirectory() + "no-such-\(UUID().uuidString)"
        let loaded = try HelperEndpointStore.load(from: path)
        #expect(loaded == nil)
    }

    @Test("垃圾字节 → load 返回 nil（不抛错）")
    func loadGarbageReturnsNil() throws {
        let path = NSTemporaryDirectory() + "garbage-\(UUID().uuidString)"
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let loaded = try HelperEndpointStore.load(from: path)
        #expect(loaded == nil)
    }

    @Test("publish 创建父目录")
    func publishCreatesParentDirectory() throws {
        let dir = NSTemporaryDirectory() + "endpointdir-\(UUID().uuidString)/sub"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let listener = NSXPCListener()
        try HelperEndpointStore.publish(listener.endpoint, to: dir + "/helper.endpoint")
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue)
    }
}
