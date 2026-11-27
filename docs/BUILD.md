# 构建说明：dislocker（Vendor/dislocker）

`scripts/build_dislocker.sh` 在本机构建 dislocker v0.7.4（`Vendor/dislocker` 子模块）
及其加密后端 mbedtls，产物重定位后放置到 `build/dist/`。

## 用法

```bash
scripts/build_dislocker.sh            # 完整构建 + 自动终验
scripts/build_dislocker.sh --clean    # 清除 scripts/.tmp/ 与 build/dist/
```

可覆盖的环境变量：`MBEDTLS_VERSION`（默认 3.6.7）、`MBEDTLS_SHA256`（已 pin）、
`JOBS`（默认 `sysctl -n hw.ncpu`）。

## 前置要求

- Xcode Command Line Tools（clang、make）、cmake（≥3.5）、git
- macFUSE（`brew install --cask macfuse`）：脚本检测 `/usr/local/include/fuse/fuse.h`
  或 `/opt/homebrew/include/fuse/fuse.h`，缺失时报错并给出安装指引

## 脚本做了什么

1. **环境预检**：cmake / git / clang / make 存在；macFUSE 头文件存在。
2. **mbedtls 3.6.7 静态构建**：从 GitHub releases 下载 tarball 到 `Vendor/mbedtls/`，
   sha256 校验（pinned 于脚本常量），Release 静态库构建安装到 `scripts/.tmp/mbedtls-install/`，
   并验证 `libmbedcrypto.a` 存在。
3. **dislocker 构建**（`scripts/.tmp/dislocker-build`）：
   `-DCRYPTO_BACKEND=mbedtls -DWITH_RUBY=OFF -DBUILD_TESTING=ON`，
   `CMAKE_PREFIX_PATH` 指向 mbedtls install。运行 `ctest`（crypto 测试必须全过），
   `make install` 到 `scripts/.tmp/dislocker-stage`。
   - FUSE 说明：dislocker 的 `cmake/FindFUSE.cmake` 通过 **pkg-config** 查找 `fuse3`
     （变量 `FUSE_INCLUDE_DIRS` / `FUSE_LIBRARIES` 来自 pkg-config）。macFUSE 5.x
     自带 `fuse3.pc`；若某环境缺失，脚本会探测标准路径生成临时 `fuse3.pc` 注入
     `PKG_CONFIG_PATH`。
4. **产物整理与重定位**（`build/dist/`）：
   - `dislocker`（= `dislocker-fuse`）与 `libdislocker.0.7.dylib` 同目录放置；
   - dylib install name 与二进制引用统一为 `@rpath/libdislocker.0.7.dylib`；
   - 二进制 rpath 收敛为 `@executable_path`（剔除指向 `scripts/.tmp` 的 rpath）；
   - 重签 ad-hoc 签名（`codesign -f -s -`）。
5. **终验**（任一失败即退出非零）：
   - `otool -L` 白名单检查：只允许系统库（`/usr/lib/`、`/System/`）、
     `/usr/local/lib/libfuse*`、`@rpath/libdislocker*`；
   - 不得出现任何 mbedTLS 动态库（验证静态链接）或 `scripts/.tmp` 路径；
   - 无参数运行 `dislocker` 输出必须含 "usage"。

## 产物使用

```bash
sudo env DISLOCKER_PASSWORD=... build/dist/dislocker -r -V /dev/diskXsY -- <mountpoint>
```

真机端到端验证见 `scripts/e2e_real_device.sh`。

## 幂等与清理

- 重复运行安全：每次重建 `scripts/.tmp/dislocker-build`、`dislocker-stage` 与 `build/dist/`；
  tarball 复用（每次运行仍做 sha256 校验）。
- `scripts/.tmp/`、`build/`、`Vendor/mbedtls/` 均已列入 `.gitignore`，不产生待提交产物。

## App Bundle 组装与签名（scripts/make_app.sh）

```bash
scripts/make_app.sh [--identity "MacLocker Dev"] [--config release] [--version 0.1.0]
```

- `--identity` 缺省 `-`（ad-hoc，不加 `--options runtime`）；传入真实 identity 时
  加 `--options runtime --timestamp=none`。
- 组装 `build/MacLocker.app`：
  - `Contents/Info.plist`：id `com.alanwang.MacLocker`，MinVersion 13.0；
    `assets/icon/AppIcon.icns` 存在才写 `CFBundleIconFile`；
    **不写 `SMPrivilegedExecutables`**（那是 SMJobBless 的键，本项目用
    SMAppService daemon 模式）。
  - 主程序 `Contents/MacOS/MacLocker`（SwiftPM 产物 MacLockerApp 改名）；
    helper `Contents/Library/LaunchServices/MacLockerHelper`。
  - `Contents/Library/LaunchDaemons/com.alanwang.MacLocker.helper.plist`：
    `BundleProgram=Contents/Library/LaunchServices/MacLockerHelper`（相对 bundle 根）、
    `MachServices={com.alanwang.MacLocker.helper: true}`（按需拉起）、
    `AssociatedBundleIdentifiers=[com.alanwang.MacLocker]`、RunAtLoad/KeepAlive=false。
  - `Contents/Resources/bin/{dislocker,libdislocker.0.7.dylib}` ← `build/dist/`，
    保持 dislocker 的 ad-hoc 签名不重签（@executable_path rpath 指向同目录）。
- 签名顺序固定：先 helper 二进制，后 app bundle（codesign 会递归封印嵌套代码）。
- 自动校验：`plutil -lint` 两个 plist、`codesign --verify --strict`、
  `codesign -dv` identity、五类产物结构断言。
  `spctl` 故意不校验：自签证书默认不被 Gatekeeper 信任，`spctl -a` 必然
  rejected，无诊断价值（分发需 Developer ID + 公证）。
- 产物：`build/MacLocker.app` 与 `build/MacLocker-<version>.zip`（zip 内含 .app）。
- 任何一步失败 `exit 1` 并给出明确原因；重复运行安全（先 `rm -rf` 旧 bundle）。

## 本机自签证书引导（scripts/sign_setup.sh）

```bash
scripts/sign_setup.sh
```

幂等创建 CN=`MacLocker Dev`（RSA 2048 / 10 年 / keyUsage=digitalSignature /
extendedKeyUsage=codeSigning / basicConstraints=CA:FALSE）：

1. 已是有效 codesigning identity → 直接退出 0；已导入未受信任 → 跳过生成/导入只补信任。
2. openssl 生成（`-addext`，旧 LibreSSL 回退 config 文件）；p12 导出用
   **legacy 3DES/SHA1** 兼容链（新版 OpenSSL `-legacy`，LibreSSL 显式
   `-certpbe/-keypbe PBE-SHA1-3DES -macalg sha1`），否则 `security import`
   报 "MAC verification failed"。导出密码 `maclocker`，导入登录钥匙串
   并 `-T /usr/bin/codesign` 授权。
3. 信任：`security add-trusted-cert -p codeSign`（用户域）。注意该命令在
   部分 macOS 上会弹 SecurityAgent 确认框等待输入密码；脚本设 90s 超时，
   超时后把证书存到 `build/MacLocker Dev.cert.pem` 并打印确切手动命令：
   ```bash
   sudo security add-trusted-cert -d -r trustRoot -p codeSign \
     -k ~/Library/Keychains/login.keychain-db "build/MacLocker Dev.cert.pem"
   ```
   （或「钥匙串访问」→ 证书简介 → 信任 → 代码签名「始终信任」。）
   手动完成信任后重跑本脚本，`find-identity -v -p codesigning` 含
   "MacLocker Dev" 即成功。
4. CI 提示：CI 环境无钥匙串/GUI，应跳过 sign_setup，仅用 ad-hoc
   `make_app.sh`（identity 缺省 `-`）；证书签名只在开发者本机做。
