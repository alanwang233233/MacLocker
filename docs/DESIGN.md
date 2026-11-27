# MacLocker 设计文档

> 状态：已经用户确认（2026-11-27）
> 决策记录：特权 Helper 守护进程方案；NTFS 挂载按钮 + 设置页可开关自动挂载；产品名 MacLocker。

## 1. 一句话定位

MacLocker 是一款 macOS 原生（SwiftUI）应用，把 dislocker 的能力包装成「一键解密 BitLocker 分区」：扫描磁盘上的 BitLocker 分区、输入 BitLocker 密码后通过 macFUSE **实时解密挂载**，产物是 `dislocker-file` 虚拟磁盘。

**边界（重要）**：
- 只负责「解密 + FUSE 实时挂载」。**NTFS 文件系统挂载/读写由用户自己的 NTFS 驱动负责**（Tuxera/Paragon/系统只读）。
- 应用提供**可选**的「尝试挂载 NTFS」按钮（内部 `hdiutil attach -imagekey diskimage-class=CRawDiskImage`），设置页可开启「解密后自动挂载」（默认关闭）。
- **禁止使用独立的 `dislocker-file` 工具**（那是复制镜像的），只允许 FUSE 实时模式 `dislocker`（即 dislocker-fuse）。

## 2. 已实证的技术事实（本机验证过）

| 事实 | 来源 |
|---|---|
| BitLocker 签名常量 `"-FVE-FS-"` 位于卷引导扇区偏移 3，8 字节 | dislocker `include/dislocker/common.h` L42 |
| 磁盘设备 `brw-r----- root:operator`，普通用户读扇区被拒 | 本机 `ls -l /dev/disk9s4`、`dd` 实测 |
| `diskutil` 会把 BitLocker 分区误报为 `exfat`，不可依赖 | 本机 `diskutil info -plist /dev/disk9s4` 实测 |
| dislocker 密码可经 `DISLOCKER_PASSWORD` 环境变量注入（无需 tty、不进 argv） | dislocker `src/accesses/user_pass/user_pass.c` `prompt_up()` L340 |
| `-u/--user-password` 与 `-p/--recovery-password` 支持 optional_argument 且 dislocker 会把 argv 中的明文打码 | dislocker `src/config.c` |
| crypto 后端走 `find_package(MbedTLS 3)` + `MbedTLS::mbedcrypto`（config 模式） | dislocker `src/CMakeLists.txt` L221 |
| macFUSE 5.1.3 已装（brew + /Library/Filesystems），dislocker v0.7.4 在本机编译过、真机挂载成功 | 用户参考记录 |
| 挂载点内出现 `dislocker-file`（实时解密虚拟盘），可用 `hdiutil attach -imagekey diskimage-class=CRawDiskImage` 加载后由系统 NTFS 驱动接管 | 用户参考记录 |

## 3. 架构

```
SwiftUI 主程序（普通用户）
 ├─ 依赖检查：macFUSE（/Library/Filesystems/macfuse.fs 或 brew libfuse）、Helper 状态、内置 dislocker 版本
 ├─ 设备发现：diskutil list -plist → 候选分区 → Helper 扇区探测（-FVE-FS- 魔数）
 ├─ 新盘监听：DiskArbitration 磁盘出现回调 → Helper 探测 → 系统通知询问是否解密
 └─ 解密 UI：SecureField 密码 / 恢复密钥 → Helper.mount → 状态徽章 → 断开 / 打开目录 / 尝试挂载 NTFS
        │ XPC (NSXPCConnection, NSSecureCoding 消息)
        ▼
特权 Helper 守护进程（root，SMAppService.daemon 注册，一次管理员授权）
 ├─ probeDevices：逐分区 pread 512B 校验偏移 3 处 "-FVE-FS-"
 ├─ mount：规划并创建 /Volumes/MacLocker-* 挂载点 → 以 root 启动 dislocker（DISLOCKER_PASSWORD 环境变量传密码）
 │         → 轮询挂载点内 dislocker-file 出现（就绪判定，超时 20s）
 ├─ unmount：终止 dislocker 进程 → umount 挂载点
 └─ 连接校验：SecCode 校验连接方（identifier + 证书 CN），防任意进程调用
        │
        ▼
dislocker -r -V /dev/diskXsY -u -- /Volumes/MacLocker-xxx   （macFUSE 实时解密，长期驻留进程）
        │
        ▼
/Volumes/MacLocker-xxx/dislocker-file  ←— 用户域：NTFS 驱动自行挂载；可选按钮代跑 hdiutil
```

**降级路径**：若 Helper 未注册（如用户下载了未签名构建），应用自动切到「每次操作弹管理员密码」的 AppleScript 通道（`PromptedGateway`），保证 CI 产物开箱可用。

## 4. 关键接口（约束所有实现的契约）

```swift
// MacLockerCore
struct CandidatePartition: Codable, Hashable, Identifiable {
    var id: String { bsdName }
    let bsdName: String          // "disk9s4"
    let devicePath: String       // "/dev/disk9s4"
    let sizeBytes: Int64
    let partitionTypeHint: String // diskutil 原始类型串
    let volumeName: String
    let isWholeDisk: Bool
    let isInternal: Bool
    let isRemovable: Bool
}
enum DiskUtilParser { static func parseListPlist(_ data: Data) throws -> [CandidatePartition] }
enum CandidateFilter { static func bitLockerCandidates(_ parts: [CandidatePartition]) -> [CandidatePartition] }
enum BitLockerProbe { static func hasSignature(inSector sector: Data) -> Bool }
enum BitLockerCredentials { case userPassword(String); case recoveryKey(String) }
struct DislockerLaunchSpec { let argv: [String]; let environment: [String: String]; let mountPoint: String; let logFile: String? }
enum DislockerCommandBuilder {
    static func makeSpec(devicePath: String, mountPoint: String, credentials: BitLockerCredentials,
                         readOnly: Bool, dislockerPath: String) -> DislockerLaunchSpec
}
enum MountPathPlanner {
    static func uniqueMountPath(label: String, bsdName: String, taken: Set<String>, root: String) -> String
}
```

```swift
// MacLockerHelperCore（XPC 消息均为 NSObject+NSSecureCoding）
@objc protocol MacLockerHelperXPC {
    func probeDevices(_ devicePaths: [String], reply: @escaping ([ProbeResult]) -> Void)
    func mount(_ request: MountRequest, reply: @escaping (MountResponse) -> Void)
    func unmount(_ mountPoint: String, reply: @escaping (MountResponse) -> Void)
    func activeMounts(reply: @escaping ([MountStatus]) -> Void)
    func helperVersion(reply: @escaping (String) -> Void)
}
// ProbeResult { devicePath, hasBitLockerSignature, error }
// MountRequest { devicePath, credentials, readOnly, labelHint, bsdName }
// MountResponse { ok, mountPoint?, dislockerPID?, errorMessage?, exitCode? }
// MountStatus { mountPoint, devicePath, pid, readOnly }
```

Helper 可执行文件支持自检 CLI（CI E2E 用）：
- `MacLockerHelper --self-test probe --image <file>` → stdout JSON
- `MacLockerHelper --version`

## 5. 检测算法

1. `diskutil list -plist`（普通用户即可）→ 全部分区。
2. 候选过滤（`CandidateFilter`）：非 whole-disk、size ≥ 32 MiB、类型不属于排除集（APFS 系、Apple 系统分区、EFI、恢复分区、交换分区）、未被挂载为 dislocker。
3. Helper `pread` 扇区 0，校验 `sector[3..<11] == "-FVE-FS-"`。
4. 展示为 BitLocker 设备列表。

## 6. 解密执行细节

- 命令：`<bundle>/Resources/bin/dislocker -r(可选) -V /dev/diskXsY -u -- /Volumes/MacLocker-xxx`
- 凭据注入：**仅** `DISLOCKER_PASSWORD` 环境变量（恢复密钥同样走此变量，dislocker 自行识别格式）。argv 严禁出现明文密码。
- 就绪判定：挂载点目录内出现 `dislocker-file` 且 `mount` 表含 `dislocker-fuse@macfuse` 条目。
- 读取模式：默认只读（`-r`），设置页可关（关闭时 UI 明确警示写操作风险）。
- 错误映射：密码错误 → dislocker 非零退出且挂载点无产物 → 友好提示「密码或恢复密钥不正确」；无 macFUSE → 依赖卡引导安装。

## 7. 工程与质量约定

- SwiftPM 单包多 target（无 xcodeproj）；Swift 5.9 tools；deployment target macOS 13。
- 测试框架 Swift Testing（`import Testing`），严禁乐观测试：每个测试必须先见 RED。
- target 划分：`MacLockerCore`（纯逻辑）、`MacLockerHelperCore`（XPC 消息 + helper 逻辑）、`MacLockerApp`（SwiftUI 主程序）、`MacLockerHelper`（守护进程）；测试 target：`MacLockerCoreTests`、`MacLockerHelperCoreTests`、`E2ETests`。
- 依赖注入一律走协议（进程执行器、扇区读取器、通知中心、DiskArbitration 监听），生产/测试双实现。
- Bundle ID：`com.alanwang.MacLocker` / `com.alanwang.MacLocker.helper`。
- 签名：本地自签证书（CN=MacLocker Dev）；CI 每次生成自签代码签名证书（CN=MacLocker Dev）并导入信任后签名；SMAuthorizedClients/SMPrivilegedExecutables 按 identifier+CN 匹配。
- 提交规范：conventional commits，原子提交（一个行为一个提交，test/feat 分离）。

## 8. 风险与对策

| 风险 | 对策 |
|---|---|
| SMAppService 对自签证书敏感 | 签名脚本 + trust 导入；失败时应用自动降级 PromptedGateway |
| CI macFUSE 安装失败 | dislocker 构建仅需 libfuse 头文件与 dylib；备选 fuse-t；构建 job 与 swift test job 分离 |
| Helper XPC 被滥用 | SecCode 校验连接方；helper 不接受相对路径挂载点；挂载点仅允许 /Volumes/MacLocker-* |
| 密码泄漏 | 仅内存 + 环境变量传递；日志/argv/XPC 序列化均不含明文；测试断言 argv 无密码 |
