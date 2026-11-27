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
