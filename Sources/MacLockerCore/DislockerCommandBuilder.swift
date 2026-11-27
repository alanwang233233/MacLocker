import Foundation

public enum BitLockerCredentials {
    case userPassword(String)
    case recoveryKey(String)
}

public struct DislockerLaunchSpec: Equatable {
    public let argv: [String]
    public let environment: [String: String]
    public let mountPoint: String
    public let logFile: String?

    public init(
        argv: [String], environment: [String: String],
        mountPoint: String, logFile: String?
    ) {
        self.argv = argv
        self.environment = environment
        self.mountPoint = mountPoint
        self.logFile = logFile
    }
}

public enum DislockerCommandBuilder {
    /// 构建启动 dislocker 的规格：凭据明文只进 environment（DISLOCKER_PASSWORD），绝不进 argv。
    public static func makeSpec(
        devicePath: String, mountPoint: String, credentials: BitLockerCredentials,
        readOnly: Bool, dislockerPath: String
    ) -> DislockerLaunchSpec {
        let credentialFlag: String
        let secret: String
        switch credentials {
        case .userPassword(let password):
            credentialFlag = "-u"
            secret = password
        case .recoveryKey(let key):
            credentialFlag = "-p"
            secret = key
        }
        var argv = [dislockerPath]
        if readOnly {
            argv.append("-r")
        }
        argv.append(contentsOf: ["-V", devicePath, credentialFlag, "--", mountPoint])
        return DislockerLaunchSpec(
            argv: argv,
            environment: ["DISLOCKER_PASSWORD": secret],
            mountPoint: mountPoint,
            logFile: nil)
    }
}
