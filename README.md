<div align="center">

# 🔐 MacLocker

**在 Mac 上，一键打开 BitLocker 加密磁盘**

让 Windows 加密的移动硬盘、U 盘，在你的 Mac 上像普通磁盘一样被打开。
插入 → 输入密码 → 完成。就这么简单。

[![CI](https://github.com/alanwang233233/MacLocker/actions/workflows/ci.yml/badge.svg)](https://github.com/alanwang233233/MacLocker/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-macOS%2013%2B-blue)](#系统要求)

</div>

---

## 它能做什么

- **自动发现**：插上带有 BitLocker 分区的硬盘/U 盘，MacLocker 自动把它列出来，不用你去猜哪个盘符是加密的
- **一键解密**：输入 BitLocker 密码（或 48 位恢复密钥），实时解密挂载——不是慢慢复制整个磁盘，而是秒级挂载、边读边解密
- **插入提醒**：新插一块 BitLocker 磁盘？系统通知问你一句「要解密吗」，点一下就开
- **可选便利**：如果你装了 NTFS 驱动（Tuxera、Paragon 等），还能顺手把解密后的 NTFS 卷挂出来直接读写

## 它不做什么（说清楚边界）

- ❌ **不是破解工具**：没有密码或恢复密钥，神仙也打不开。BitLocker 的数学就是为此设计的
- ❌ **不负责 NTFS 读写**：解密挂载后的 NTFS 卷怎么读写，由你自己装的 NTFS 驱动决定（macOS 自带只读）。MacLocker 只负责把加密壳打开
- ❌ **不复制数据**：用的是实时解密（FUSE 虚拟磁盘），不占用双倍空间、不用等几小时拷贝

## 三步上手

### 第 1 步：安装 macFUSE（一次即可）

```bash
brew install --cask macfuse
```

> 没装 Homebrew？去 [macfuse.io](https://osxfuse.github.io/) 下载安装包。装完按提示重启一次电脑。

### 第 2 步：下载 MacLocker

去 [Releases](https://github.com/alanwang233233/MacLocker/releases) 页面下载最新的 `MacLocker-x.x.x.zip`，解压，把 MacLocker.app 拖进「应用程序」。

> Release 包为 Universal 双架构（Apple Silicon 与 Intel 通用），下载即用。

### 第 3 步：打开，点解密

第一次打开会请你授权两件小事：

1. **管理员密码**（一次）：用于安装特权小助手（经典 launchd 守护进程），之后所有操作不再打扰你
2. **通知权限**（可选）：用于「新盘插入提醒」

然后就绪了——插入磁盘，点「解密」，输密码，走人。

## 常见问题

<details>
<summary><b>我的密码是 48 位恢复密钥，能用吗？</b></summary>

能。解密面板里切到「使用恢复密钥」，把那串数字粘进去就行（空格和横杠都无所谓）。
</details>

<details>
<summary><b>为什么默认只读挂载？</b></summary>

安全习惯：加密卷上的写入一旦出错，代价是整个卷的数据。想开启写入？设置里关掉「默认只读挂载」，风险自担。
</details>

<details>
<summary><b>我的密码安全吗？</b></summary>

密码只在内存里走一条受签名校验保护的 XPC 通道（特权助手校验调用方代码签名），**不落盘、不进命令行、不上传任何服务器**。整条链路开源，欢迎审计。
</details>

<details>
<summary><b>解密之后怎么浏览文件？</b></summary>

挂载完成后点「挂载 NTFS」按钮，你的 NTFS 驱动会接管——Finder 里直接出现熟悉的卷。或者按界面提示的路径手动处理，主动权在你。
</details>

<details>
<summary><b>Intel Mac 怎么装？</b></summary>

直接下载 Release 里的 zip 即可——v0.1.1 起所有产物都是 Universal 双架构，Intel 芯片原生运行。
</details>

## 日志排查

挂载失败先看 `~/Library/Logs/MacLocker/`（app 操作日志，降级模式的 dislocker 输出也在这里）。特权助手路径的日志位于 `/Library/Logs/MacLocker/`（`daemon.log` 记录连接与引擎调用，`dislocker.log` 是解密引擎输出）；设置面板底部可一键打开日志文件夹。

## 从源码构建

```bash
git clone --recursive https://github.com/alanwang233233/MacLocker.git
cd MacLocker
./scripts/build_dislocker.sh        # 编译解密引擎（含依赖，全自动）
swift test                          # 跑测试套件（270+ 项）
./scripts/make_app.sh               # 组装 build/MacLocker.app
```

更详细的构建与签名说明见 [docs/BUILD.md](docs/BUILD.md)，设计文档见 [docs/DESIGN.md](docs/DESIGN.md)。

## 系统要求

| 项目 | 要求 |
|---|---|
| macOS | 13 Ventura 或更新 |
| macFUSE | 4.x+（硬依赖，解密引擎靠它工作） |
| 芯片 | Apple Silicon / Intel（Release 产物为 Universal 双架构） |
| BitLocker 密码或恢复密钥 | 必须——这是你数据的钥匙，我们没有后门 |

## 技术一句话

SwiftUI 原生应用 + [dislocker](https://github.com/Aorimn/dislocker)（静态链接 mbedTLS，关闭 Ruby）+ macFUSE 实时解密 + 经典 launchd 特权助手（Universal 双架构，XPC 传输 + 代码签名校验门；弱网环境自动降级为管理员逐次授权模式）。检测原理是读取分区引导扇区的 BitLocker 魔数，不依赖 macOS 的文件系统识别（它经常认错）。全部细节见设计文档。

## 致谢

- [dislocker](https://github.com/Aorimn/dislocker) by Romain Coltel — BitLocker 解密核心
- [macFUSE](https://osxfuse.github.io/) — macOS 用户态文件系统框架
- 所有 issue 与 PR 的贡献者

## License

[MIT](LICENSE)

---

<div align="center">

**English TL;DR** — MacLocker is a native SwiftUI macOS app that mounts BitLocker-encrypted volumes with one click, powered by dislocker + macFUSE (real-time decryption, no disk copying). It auto-detects BitLocker partitions via boot-sector magic, prompts you when a new encrypted disk is plugged in, and leaves NTFS mounting to your own NTFS driver. Requires macOS 13+, macFUSE, and your BitLocker password (this is not a cracking tool).

</div>
