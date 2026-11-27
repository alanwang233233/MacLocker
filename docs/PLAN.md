# MacLocker 实施计划

> 执行方式：superpowers 子代理驱动开发。每个任务派发全新子代理，强制 TDD（先 RED 后 GREEN），完成后两段式评审（规格符合度 → 代码质量）。
> 通用规则：所有测试用 Swift Testing；每个任务的「验证」必须真实跑过；提交信息严格按下文给出；业务代码一律先有失败测试。

## Phase 0 — 基建（主代理直接执行，非业务代码）

- [x] T0.1 目录骨架 + git init（main 分支）
- [ ] T0.2 提交 chore: add gitignore and MIT license
- [ ] T0.3 SwiftPM 骨架（Package.swift + 四个 target 占位 + 三个测试 target；`swift build` 与 `swift test` 基线绿）→ chore: scaffold SwiftPM project
- [ ] T0.4 docs/DESIGN.md + docs/PLAN.md → docs: add design document and implementation plan
- [ ] T0.5 dislocker 子模块（v0.7.4，Vendor/dislocker）→ chore: vendor dislocker v0.7.4 as git submodule
- [ ] T0.6 开分支 feature/mvp

## Phase 1 — MacLockerCore（纯逻辑，TDD）

### T1.1 diskutil plist 解析
- 文件：`Sources/MacLockerCore/DiskUtilParser.swift`；测试 `Tests/MacLockerCoreTests/DiskUtilParserTests.swift`；夹具 `Tests/MacLockerCoreTests/Fixtures/`（真实采样脱敏 plist + 合成 plist）
- 行为：`parseListPlist(Data) throws -> [CandidatePartition]`；解析 AllDisksAndPartitions、DiskIdentifier、VolumeName、PartitionFilesystemType/PartitionType、TotalSize、整盘/内外置/可移动标志；坏数据抛 `ParseError`
- 边界用例：空磁盘、无分区表 MBR、缺 TotalSize、非 plist 垃圾数据
- 验证：`swift test --filter DiskUtilParserTests` 全绿；RED 阶段截图记录在任务报告
- 提交：`test: add diskutil plist parsing contract tests` → `feat: parse diskutil list -plist inventory`

### T1.2 候选过滤
- 文件：`Sources/MacLockerCore/CandidateFilter.swift` + 测试
- 规则：排除 wholeDisk、size < 32MiB、类型前缀 `Apple_`/`apfs`/`EFI`/`Recovery`/`swap`/`Linux`；保留 Microsoft Basic Data、exfat、unknown、空类型
- 提交：`test: define bitlocker candidate filtering rules` → `feat: filter bitlocker candidate partitions`

### T1.3 魔数探测
- 文件：`Sources/MacLockerCore/BitLockerProbe.swift` + 测试
- 行为：`hasSignature(inSector: Data) -> Bool`：`sector.count >= 11 && sector[3..<11] == "-FVE-FS-"`（bytes）；<11 字节返回 false
- 用例：精确扇区夹具（手工构造 512B，含 0x1FE 0x55AA 可不校验）、偏移错位负例、空数据、恰好 11 字节
- 提交：`test: pin bitlocker boot sector signature contract` → `feat: detect bitlocker boot sector signature`

### T1.4 挂载点规划
- 文件：`Sources/MacLockerCore/MountPathPlanner.swift` + 测试
- 行为：`uniqueMountPath(label:bsdName:taken:root:)`；名形如 `MacLocker-<label 或 bsdName>`；清洗非法字符（`/:` 等→`-`，空 label 用 bsdName）；冲突追加 `-2`/`-3`；始终以 `root` 为前缀
- 提交：`test: define mount path planning rules` → `feat: plan unique bitlocker mount paths`

### T1.5 dislocker 命令构建
- 文件：`Sources/MacLockerCore/DislockerCommandBuilder.swift` + 测试
- 行为：`makeSpec(...)` 产出 argv `[dislockerPath, "-r"?, "-V", devicePath, credentialsFlag("-u"), "--", mountPoint]`（recoveryKey 时 flag 为 `-p`）；environment 仅含 `DISLOCKER_PASSWORD`；断言 argv 与 environment 不含明文密码（专项测试）
- 提交：`test: pin dislocker command contract and password hygiene` → `feat: build dislocker launch specification`

### T1.6 设备目录聚合
- 文件：`Sources/MacLockerCore/DeviceCatalog.swift` + 测试
- 行为：`assemble(candidates:[CandidatePartition], probeResults:[String: Bool], mountedPoints: Set<String>) -> [BitLockerDevice]`（按 disk 编号排序，已挂载 dislocker 点位标记 mounted）
- 提交：`test: define device catalog assembly` → `feat: assemble bitlocker device catalog`

## Phase 2 — HelperCore 与守护进程（TDD）

### T2.1 XPC 消息类型
- 文件：`Sources/MacLockerHelperCore/Messages.swift` + 测试
- 内容：`ProbeResult/MountRequest/MountResponse/MountStatus`（NSObject+NSSecureCoding）、`BitLockerCredentials` 的 NSSecureCoding 封装（kind + secret）、协议 `MacLockerHelperXPC`、`helperMachServiceName`、`protocolVersion`
- 验证：NSSecureCoding 往返编解码测试（含支持类白名单 `supportedClasses`）
- 提交：`test: pin xpc message secure coding roundtrip` → `feat: define helper xpc messages and protocol`

### T2.2 扇区读取器
- 文件：`Sources/MacLockerHelperCore/SectorReader.swift` + 测试
- 内容：`protocol RawSectorReader { func readBootSector(path: String) throws -> Data }`；实现 `FileSectorReader`（`open`+`pread` 512B，失败抛错）；合成镜像夹具（临时目录写 512B）
- 提交：`test: cover boot sector raw reading` → `feat: read boot sectors for probing`

### T2.3 dislocker 进程管理器
- 文件：`Sources/MacLockerHelperCore/DislockerLauncher.swift` + 测试
- 内容：`protocol ProcessSpawner { func spawn(spec: DislockerLaunchSpec) throws -> pid_t; func terminate(pid: pid_t) }`；`DislockerLauncher.mount(spec:readiness:)`：spawn → 轮询 `readiness(mountPoint)`（默认：挂载点/dislocker-file 存在，200ms 间隔，20s 超时）→ MountResponse；`unmount`：terminate → `umount` 命令执行 → 确认消失
- 测试：stub spawner；E2E 用真实 stub 可执行脚本（scripts/test-support/fake-dislocker.sh：创建 dislocker-file 后驻留，SIGTERM 时清理）驱动真实 Process 生命周期与就绪轮询
- 提交：`test: pin dislocker lifecycle and readiness contract` → `feat: manage dislocker process lifecycle`

### T2.4 Helper 守护进程
- 文件：`Sources/MacLockerHelperCore/MountRegistry.swift`、`Sources/MacLockerHelperCore/HelperEngine.swift`、`Sources/MacLockerHelper/main.swift` + 测试
- 行为：MountRegistry（内存态 mounts 表 + `activeMounts`）；HelperEngine 实现 XPC 各方法（probe 用 RawSectorReader、mount 用 Planner+Launcher、连接方 SecCode 校验钩子注入）；main.swift：launchd 模式（`NSXPCListener(machServiceName:)`）+ `--self-test probe --image` + `--version`
- 验证：registry 单测；E2E 中 spawn helper 二进制跑 self-test 对夹具镜像断言 JSON 输出
- 提交：`test: cover mount registry state` → `feat: implement helper engine and daemon entry`

### T2.5 应用侧网关
- 文件：`Sources/MacLockerHelperCore/PrivilegedGateway.swift`、`Sources/MacLockerHelperCore/HelperClient.swift`、`Sources/MacLockerHelperCore/PromptedGateway.swift` + 测试
- 内容：`protocol PrivilegedGateway { probe/mount/unmount/activeMounts }`（async）；`HelperClient`（SMAppService 注册 + NSXPCConnection 封装，connection 系协议注入以便 mock）；`PromptedGateway`（osascript do shell script with administrator privileges：probe 用 `dd|xxd -p` 十六进制回传，mount 用 nohup 启动 dislocker）；`GatewayFactory.auto()`：helper 可用→HelperClient，否则 PromptedGateway
- 验证：mock 通道下的回退选择逻辑；PromptedGateway 的命令拼装单测（断言无密码进 argv，走环境变量前缀 `DISLOCKER_PASSWORD=… dislocker`）
- 提交：`test: pin gateway fallback policy` → `feat: add helper client and prompted fallback gateway`

## Phase 3 — App（SwiftUI）

### T3.1 依赖检查
- 文件：`Sources/MacLockerApp/DependencyChecker.swift` + 测试（放 `Tests/E2ETests/DependencyE2E.swift` 或 CoreTests）
- 内容：`DependencyChecker` 检查 macFUSE（/Library/Filesystems/macfuse.fs、/usr/local/lib/libfuse.2.dylib、brew list 三选一存在）、Helper 注册状态（SMAppService.status）、内置 dislocker（Bundle 资源存在且 `--version` 可执行）→ `DependencyReport`；路径全部注入便于测试
- 提交：`test: define dependency checking contract` → `feat: check macfuse helper and dislocker dependencies`

### T3.2 设备扫描服务与视图模型
- 文件：`Sources/MacLockerApp/DeviceScanner.swift`、`Sources/MacLockerApp/DeviceListModel.swift` + 测试
- 内容：`ProcessRunner` 协议（diskutil 调用注入）；DeviceScanner：diskutil→filter→gateway.probe→catalog；DeviceListModel（@Observable）：`states: idle/scanning/loaded([BitLockerDevice])/error`、refresh()、去重
- 提交：`test: cover scanning orchestration with stubs` → `feat: orchestrate device scanning and list model`

### T3.3 解密流程视图模型
- 文件：`Sources/MacLockerApp/DecryptFlowModel.swift` + 测试
- 内容：凭据输入校验（恢复密钥格式宽松校验 8 段）、mount 调用、状态机 idle/mounting/succeeded/failed、错误文案映射（错误密码/无 macFUSE/未知）、unmount、autoMountNTFS 设置读取
- 提交：`test: pin decrypt flow state machine` → `feat: drive decrypt flow view model`

### T3.4 新盘监听与通知
- 文件：`Sources/MacLockerApp/DiskWatcher.swift`、`Sources/MacLockerApp/NotificationRouter.swift` + 测试
- 内容：`protocol DiskAppearanceWatching`；`DiskArbitrationWatcher`（DARegisterDiskAppearedCallback，整盘 diskN 才报）；`NotificationRouter`：`UNUserNotificationCenter` 协议封装，授权惰性请求（首个事件或用户开设置开关时），未授权→应用内横幅事件；点击通知 → 深链打开对应设备密码面板（UserDefaults/Darwin 通知传递）
- 提交：`test: cover new disk watch and notify policy` → `feat: watch disk arrivals and route notifications`

### T3.5 SwiftUI 界面
- 文件：`Sources/MacLockerApp/Views/*.swift`（MainWindow、DependencyCard、DeviceRow、PasswordSheet、SettingsView、Badge）
- 内容：全部绑定既有 Model；Dark Mode 语义色、Dynamic Type、44pt 触控、accessibilityLabel 齐全；空态/错误态引导文案；每行操作：解密/断开/打开目录/尝试挂载 NTFS
- 验证：`swift build` 通过 + 每个控件 a11y label 走查（代码评审项）；VM 层已测
- 提交：`feat: build main window password sheet and settings ui`

### T3.6 hdiutil NTFS 便利挂载
- 文件：`Sources/MacLockerApp/NTFSConvenienceMounter.swift` + 测试
- 内容：`hdiutil attach -imagekey diskimage-class=CRawDiskImage <dislocker-file>`；解析输出 disk 标识；超时与失败提示；设置项 `autoMountNTFS`（默认 false）触发于解密成功后
- 提交：`test: pin hdiutil attach output parsing` → `feat: add optional ntfs convenience mounting`

## Phase 4 — 构建与打包脚本

### T4.1 build_dislocker.sh
- 文件：`scripts/build_dislocker.sh`
- 步骤：submodule init → 下载 mbedtls 3.6.7 源码（sha256 校验）→ 静态构建（`-DUSE_SHARED_MBEDTLS_LIBRARY=OFF -DUSE_STATIC_MBEDTLS_LIBRARY=ON -DENABLE_TESTING=OFF -DENABLE_PROGRAMS=OFF`）→ dislocker cmake（`-DCRYPTO_BACKEND=mbedtls -DWITH_RUBY=OFF -DCMAKE_PREFIX_PATH=<mbedtls-install> -DBUILD_TESTING=ON`）→ 构建 + ctest → 产出 `build/dist/{dislocker,libdislocker*.dylib}` → `otool -L` 断言仅依赖系统库/macFUSE/libdislocker
- 提交：`build: compile dislocker with static mbedtls and no ruby`

### T4.2 make_app.sh
- 文件：`scripts/make_app.sh`、`scripts/app-Info.plist`、`scripts/helper-Info.plist`
- 步骤：组装 `MacLocker.app`（Contents/MacOS、Library/LaunchServices/MacLockerHelper、Resources/bin/dislocker、Resources/*.plist、Assets.car 图标）；codesign（--timestamp none，identity 参数化，默认 ad-hoc；SMPrivilegedExecutables/SMAuthorizedClients 已在两个 Info.plist）；`codesign --verify --deep --strict` 自检
- 提交：`build: assemble and codesign maclocker app bundle`

### T4.3 应用图标
- 文件：`scripts/make_icon.sh`、`assets/icon/icon_*.png`
- 步骤：ImageGen 生成 1024 主图 → sips 缩放 16/32/64/128/256/512/1024+@2x → iconutil 出 `AppIcon.icns`
- 提交：`assets: add app icon and generation script`

### T4.4 sign_setup.sh（本机自签证书）
- 文件：`scripts/sign_setup.sh`
- 步骤：openssl 生成 Code Signing EKU 自签证书（CN=MacLocker Dev）→ `security import` → `security add-trusted-cert`（用户域）→ `security find-identity` 验证；幂等
- 提交：`build: add self signed codesign bootstrap script`

### T4.5 真机 E2E 脚本
- 文件：`scripts/e2e_real_device.sh`
- 步骤：参数 device；`read -s` 收密码（不回显不落盘）；helper `--self-test probe` 验魔数；`sudo -E DISLOCKER_PASSWORD=$PW dislocker -r -V $DEV -- /tmp/maclocker-e2e`（密码仅经环境变量）→ 断言 dislocker-file 出现 → umount 清理 → PASS/FAIL
- 提交：`test: add real device e2e script for local verification`

## Phase 5 — CI

### T5.1 ci.yml
- 文件：`.github/workflows/ci.yml`
- jobs：`swift-test`（macos-15，xcode-select stable，swift build/test）；`dislocker`（brew install --cask macfuse → build_dislocker.sh → 上传 dist 产物）；`app`（needs 前两者：下载产物 → 生成自签证书（CN=MacLocker Dev）导入信任 → make_app.sh --identity "MacLocker Dev" → zip 上传 artifact；tag 触发 release 上传）
- 触发：push/PR 到 main；concurrency 取消旧跑
- 提交：`ci: build test and package on github actions`

### T5.2 CI 追绿
- 监控首轮 Actions 结果，修复（macfuse cask 静默、证书信任、SDK 版本等）
- 提交：`fix(ci): ...`（按实际问题）

## Phase 6 — 文档与发布

- [ ] T6.1 README.md（新手友好中文为主+英文简介、三步上手、能做/不能做、FAQ、致谢）→ `docs: write beginner friendly readme`
- [ ] T6.2 本机 QA：真机跑 e2e_real_device.sh（用户参与输密码）、App 启动/Helper 注册/通知全流程走查
- [ ] T6.3 收尾：feature/mvp 全绿 → 合并 main → 打 tag v0.1.0 → 创建 GitHub 公开仓库 `MacLocker` → push → 盯 CI 绿 → Release 挂 .app 产物
