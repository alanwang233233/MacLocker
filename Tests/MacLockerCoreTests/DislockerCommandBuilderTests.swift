import Testing
@testable import MacLockerCore

@Suite("DislockerCommandBuilderTests")
struct DislockerCommandBuilderTests {
    private let device = "/dev/disk9s4"
    private let mountPoint = "/Volumes/MacLocker-vault"
    private let dislocker = "/usr/local/bin/dislocker"

    @Test("只读 + 用户密码：argv 逐元素精确断言，密码不进 argv")
    func readOnlyUserPasswordArgv() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .userPassword("S3cret!"), readOnly: true,
            dislockerPath: dislocker)
        let expected = [dislocker, "-r", "-V", device, "-u", "--", mountPoint]
        #expect(spec.argv == expected)
        #expect(!spec.argv.joined(separator: " ").contains("S3cret!"))
    }

    @Test("读写 + 恢复密钥：无 -r，flag 为 -p")
    func readWriteRecoveryKeyArgv() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .recoveryKey("123456-654321"), readOnly: false,
            dislockerPath: dislocker)
        let expected = [dislocker, "-V", device, "-p", "--", mountPoint]
        #expect(spec.argv == expected)
    }

    @Test("读写 + 用户密码：flag 为 -u 且密码不进 argv")
    func readWriteUserPasswordArgv() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .userPassword("pw"), readOnly: false,
            dislockerPath: dislocker)
        let expected = [dislocker, "-V", device, "-u", "--", mountPoint]
        #expect(spec.argv == expected)
        #expect(!spec.argv.joined(separator: " ").contains("pw"))
    }

    @Test("只读 + 恢复密钥：argv 不含恢复密钥明文")
    func readOnlyRecoveryKeyArgv() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .recoveryKey("999999"), readOnly: true,
            dislockerPath: dislocker)
        #expect(spec.argv.contains("-r"))
        #expect(spec.argv.contains("-p"))
        #expect(!spec.argv.joined(separator: " ").contains("999999"))
    }

    @Test("environment 恒仅含 DISLOCKER_PASSWORD 且值为凭据明文（用户密码）")
    func environmentHoldsPasswordOnly() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .userPassword("S3cret!"), readOnly: true,
            dislockerPath: dislocker)
        #expect(spec.environment == ["DISLOCKER_PASSWORD": "S3cret!"])
    }

    @Test("environment 恒仅含 DISLOCKER_PASSWORD 且值为凭据明文（恢复密钥）")
    func environmentHoldsRecoveryKeyOnly() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .recoveryKey("123456"), readOnly: false,
            dislockerPath: dislocker)
        #expect(spec.environment == ["DISLOCKER_PASSWORD": "123456"])
    }

    @Test("mountPoint 与 logFile 按规格固定")
    func mountPointAndLogFile() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .userPassword("pw"), readOnly: true,
            dislockerPath: dislocker)
        #expect(spec.mountPoint == mountPoint)
        #expect(spec.logFile == nil)
    }

    // MARK: - logFile 参数（诊断日志）

    @Test("logFile 非 nil：argv 追加 -l <path>（凭据 flag 之后、-- 之前）且回填 spec.logFile")
    func logFileAppendedBetweenCredentialFlagAndDoubleDash() {
        let logFile = "/Library/Logs/MacLocker/dislocker.log"
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .userPassword("S3cret!"), readOnly: true,
            dislockerPath: dislocker, logFile: logFile)
        let expected = [dislocker, "-r", "-V", device, "-u", "-l", logFile, "--", mountPoint]
        #expect(spec.argv == expected)
        #expect(spec.logFile == logFile)
        #expect(!spec.argv.joined(separator: " ").contains("S3cret!"))
    }

    @Test("logFile 非 nil：恢复密钥 + 读写时 -l 同样插在 -p 之后、-- 之前")
    func logFileWithRecoveryKeyReadWrite() {
        let logFile = "/tmp/dislocker-test.log"
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .recoveryKey("123456"), readOnly: false,
            dislockerPath: dislocker, logFile: logFile)
        let expected = [dislocker, "-V", device, "-p", "-l", logFile, "--", mountPoint]
        #expect(spec.argv == expected)
        #expect(spec.logFile == logFile)
    }

    @Test("logFile 缺省（nil）：argv 与旧契约逐字节一致，spec.logFile 为 nil")
    func defaultNilLogFileKeepsLegacyArgv() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .userPassword("pw"), readOnly: true,
            dislockerPath: dislocker)
        let expected = [dislocker, "-r", "-V", device, "-u", "--", mountPoint]
        #expect(spec.argv == expected)
        #expect(spec.logFile == nil)
    }

    @Test("logFile 非 nil：environment 凭据卫生不受影响")
    func logFileKeepsEnvironmentCredentialOnly() {
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: device, mountPoint: mountPoint,
            credentials: .userPassword("S3cret!"), readOnly: true,
            dislockerPath: dislocker, logFile: "/tmp/l.log")
        #expect(spec.environment == ["DISLOCKER_PASSWORD": "S3cret!"])
    }
}
