import Testing
import Foundation
import MacLockerHelperCore

/// 文件 IPC 端到端：真实目录 + 真实轮询循环 + FileIpcConnection（withRemoteProxy 语义）。
@Suite
struct FileIpcTests {
    private func makeDir() -> String {
        let dir = NSTemporaryDirectory() + "fileipc-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 桥接：非异步 reply 风格的代理方法 → await 返回值。
    private func probeVia(
        _ client: FileIpcConnection, devicePaths: [String]
    ) async throws -> XPCProbeResult {
        try await client.withRemoteProxy { proxy in
            await withCheckedContinuation { continuation in
                proxy.probeDevices(XPCProbeRequest(devicePaths: devicePaths)) { result in
                    continuation.resume(returning: result)
                }
            }
        }
    }

    @Test("客户端与服务端一轮往返（probe：签名按设备区分）")
    func roundtripProbe() async throws {
        let dir = makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let server = FileIpcServer(directory: dir) { request in
            let response = FileIpcResponse(id: request.id)
            var responseCopy = response
            responseCopy.probeItems = request.devicePaths?.map {
                FileIpcProbeItem(devicePath: $0, hasBitLockerSignature: $0 == "/dev/disk9s4",
                                 errorMessage: nil)
            }
            return responseCopy
        }
        server.start()
        defer { server.stop() }

        let client = FileIpcConnection(directory: dir, replyTimeout: 5)
        let result = try await probeVia(client, devicePaths: ["/dev/disk9s3", "/dev/disk9s4"])

        #expect(result.items.count == 2)
        #expect(result.items[0].hasBitLockerSignature == false)
        #expect(result.items[1].hasBitLockerSignature == true)
    }

    @Test("helperVersion 与 activeMounts 往返")
    func roundtripVersionAndMounts() async throws {
        let dir = makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let server = FileIpcServer(directory: dir) { request in
            let response = FileIpcResponse(id: request.id)
            var responseCopy = response
            if request.op == .helperVersion {
                responseCopy.version = "0.1.0"
            }
            if request.op == .activeMounts {
                responseCopy.activeMounts = [FileIpcMountStatus(
                    mountPoint: "/Volumes/X", devicePath: "/dev/disk1s1",
                    pid: 7, readOnly: true)]
            }
            return responseCopy
        }
        server.start()
        defer { server.stop() }

        let client = FileIpcConnection(directory: dir, replyTimeout: 5)
        let version: String = try await client.withRemoteProxy { proxy in
            await withCheckedContinuation { continuation in
                proxy.helperVersion { continuation.resume(returning: $0) }
            }
        }
        #expect(version == "0.1.0")

        let mounts: [XPCMountStatus] = try await client.withRemoteProxy { proxy in
            await withCheckedContinuation { continuation in
                proxy.activeMounts { array in
                    continuation.resume(returning: (array as? [XPCMountStatus]) ?? [])
                }
            }
        }
        #expect(mounts.count == 1 && mounts[0].pid == 7)
    }

    @Test("无响应 → 代理按超时回填 errorMessage（不悬挂）")
    func timeoutPath() async throws {
        let dir = makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // 不启动 server——客户端应在超时后收到错误
        let client = FileIpcConnection(directory: dir, replyTimeout: 0.3)
        let result = try await probeVia(client, devicePaths: ["/dev/disk1s1"])
        #expect(result.items.count == 1)
        #expect(result.items[0].errorMessage == "特权 Helper 响应超时")
    }

    @Test("损坏的请求文件被服务端清理")
    func corruptRequestRemoved() async throws {
        let dir = makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let corrupt = (dir as NSString).appendingPathComponent("request-bad.json")
        try Data([0xDE, 0xAD]).write(to: URL(fileURLWithPath: corrupt))

        var handled = 0
        let server = FileIpcServer(directory: dir) { _ in
            handled += 1
            return FileIpcResponse(id: "x")
        }
        server.start()
        try? await Task.sleep(nanoseconds: 600_000_000)
        server.stop()

        #expect(!FileManager.default.fileExists(atPath: corrupt))
        #expect(handled == 0)
    }
}
