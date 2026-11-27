import Foundation
import Testing
import MacLockerCore

/// T2.4：MacLockerHelper 自测入口 E2E —— 直接运行 helper 可执行文件。
/// self-test probe 走文件路径（FileSectorReader），CI 无需 root。
@Suite(.serialized)
struct HelperSelfTestE2ETests {
    // MARK: - helper 可执行文件定位（static 缓存，全部用例共享）

    /// swift build --show-bin-path 输出即 bin 目录；构建失败则 nil（用例记 Issue）。
    private static let helperBinaryPath: String? = {
        let packageRoot = URL(fileURLWithPath: #filePath)      // .../Tests/E2ETests/xxx.swift
            .deletingLastPathComponent()                       // .../Tests/E2ETests
            .deletingLastPathComponent()                       // .../Tests
            .deletingLastPathComponent()                       // 包根
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["swift", "build", "--show-bin-path", "--disable-sandbox"]
        process.currentDirectoryURL = packageRoot
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let binPath = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let binPath else { return nil }
        let helper = URL(fileURLWithPath: binPath)
            .appendingPathComponent("MacLockerHelper").path
        return FileManager.default.isExecutableFile(atPath: helper) ? helper : nil
    }()

    // MARK: - 夹具辅助

    private func makeImage(withSignature: Bool) throws -> String {
        var sector = Data(count: 512)
        if withSignature {
            let signature = Array("-FVE-FS-".utf8)
            for (offset, byte) in signature.enumerated() {
                sector[3 + offset] = byte
            }
        } else {
            for i in 0..<512 { sector[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
        }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclocker-e2e-\(UUID().uuidString).img").path
        try sector.write(to: URL(fileURLWithPath: path))
        return path
    }

    private func runHelper(_ arguments: [String], at path: String) throws -> (stdout: String, code: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "", process.terminationStatus)
    }

    // MARK: - 用例

    @Test("self-test probe：带签名的 512B 夹具 → 退出 0，JSON hasBitLockerSignature=true")
    func selfTestProbeDetectsSignature() throws {
        guard let helper = Self.helperBinaryPath else {
            Issue.record("未能定位 MacLockerHelper 可执行文件（swift build --show-bin-path 失败？）")
            return
        }
        let image = try makeImage(withSignature: true)
        defer { try? FileManager.default.removeItem(atPath: image) }

        let (stdout, code) = try runHelper(["--self-test", "probe", "--image", image], at: helper)

        #expect(code == 0)
        guard let json = try? JSONSerialization.jsonObject(
            with: Data(stdout.utf8)) as? [String: Any] else {
            Issue.record("stdout 不是合法 JSON：\(stdout)")
            return
        }
        #expect(json["image"] as? String == image)
        #expect(json["hasBitLockerSignature"] as? Bool == true)
        #expect(json["error"] == nil)
    }

    @Test("self-test probe：无签名夹具 → 退出 0，JSON hasBitLockerSignature=false")
    func selfTestProbeNoSignature() throws {
        guard let helper = Self.helperBinaryPath else {
            Issue.record("未能定位 MacLockerHelper 可执行文件")
            return
        }
        let image = try makeImage(withSignature: false)
        defer { try? FileManager.default.removeItem(atPath: image) }

        let (stdout, code) = try runHelper(["--self-test", "probe", "--image", image], at: helper)

        #expect(code == 0)
        guard let json = try? JSONSerialization.jsonObject(
            with: Data(stdout.utf8)) as? [String: Any] else {
            Issue.record("stdout 不是合法 JSON：\(stdout)")
            return
        }
        #expect(json["image"] as? String == image)
        #expect(json["hasBitLockerSignature"] as? Bool == false)
    }

    @Test("self-test probe：不存在的镜像 → 退出 1，stdout 含 error")
    func selfTestProbeMissingImage() throws {
        guard let helper = Self.helperBinaryPath else {
            Issue.record("未能定位 MacLockerHelper 可执行文件")
            return
        }
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-such-\(UUID().uuidString).img").path

        let (stdout, code) = try runHelper(["--self-test", "probe", "--image", missing], at: helper)

        #expect(code == 1)
        #expect(stdout.contains("error"))
        #expect(stdout.contains(missing))
    }

    @Test("--version：stdout 以 MacLockerHelper 开头并含 CoreInfo.version")
    func versionOutput() throws {
        guard let helper = Self.helperBinaryPath else {
            Issue.record("未能定位 MacLockerHelper 可执行文件")
            return
        }

        let (stdout, code) = try runHelper(["--version"], at: helper)

        #expect(code == 0)
        #expect(stdout.hasPrefix("MacLockerHelper "))
        #expect(stdout.contains(CoreInfo.version))
    }
}
