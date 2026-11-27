#!/bin/bash
# e2e_real_device.sh —— 真机 BitLocker 磁盘手动 E2E 验证（本机运行，CI 不跑）。
#
# 用法：
#   scripts/e2e_real_device.sh /dev/diskXsY
#
# 流程：
#   1. 前置检查：设备文件存在、build/dist/dislocker 已构建、MacLockerHelper 可定位；
#   2. 魔数探测：sudo dd 读取 512B 引导扇区 → MacLockerHelper --self-test probe
#      断言 hasBitLockerSignature true（临时文件即用即删）；
#   3. dislocker 挂载：后台启动，30s 内等待 <mp>/dislocker-file 出现；
#   4. PASS：给出手动挂载 NTFS 的提示命令；FAIL：提示密码可能不对；
#   5. 收尾：清理 dislocker 进程、umount、删除挂载点与临时文件，unset 密码变量。
#
# 安全纪律（务必阅读）：
#   - 磁盘密码经 read -rs 收集：不回显、不落盘、不写入命令行参数；
#     仅存于本 shell 变量，并以环境变量形式传递给 dislocker。
#   - sudo 会滤除大部分环境变量，故用 `sudo env DISLOCKER_PASSWORD="$PW" ...`
#     显式注入（env 方式普遍可行）。密码只存在于本机进程环境中。
#   - sudo 用于：读磁盘扇区（dd）与访问块设备（dislocker）需要 root 权限。
#   - 本脚本只读磁盘：dd 仅读 512B，dislocker -r 只读挂载。不会写入设备。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DISLOCKER="$ROOT_DIR/build/dist/dislocker"
POLL_TIMEOUT=30

DEV="${1:-}"
if [ -z "$DEV" ]; then
  echo "用法：scripts/e2e_real_device.sh /dev/diskXsY"
  echo ""
  echo "对真实 BitLocker 分区执行端到端验证（魔数探测 + dislocker 只读挂载）。"
  echo "示例：scripts/e2e_real_device.sh /dev/disk4s1"
  exit 1
fi

# ---------- 收尾清理（任何失败路径都执行） ----------
DIS_PID=""
TMPIMG=""
MP=""

cleanup() {
  if [ -n "$DIS_PID" ] && kill -0 "$DIS_PID" 2>/dev/null; then
    kill "$DIS_PID" 2>/dev/null || true
    wait "$DIS_PID" 2>/dev/null || true
  fi
  # 兜底：按挂载点匹配可能残留的 dislocker 进程
  if [ -n "$MP" ]; then
    pkill -f "dislocker.*$MP" 2>/dev/null || true
    sudo umount "$MP" 2>/dev/null || true
    rmdir "$MP" 2>/dev/null || true
  fi
  [ -n "$TMPIMG" ] && rm -f "$TMPIMG" && true
  unset PW || true
}
trap cleanup EXIT

# ---------- a. 前置检查 ----------
if [ ! -e "$DEV" ]; then
  echo "错误：设备不存在：$DEV"
  echo "（用 diskutil list 查看磁盘与分区标识；BitLocker 分区通常是类型 Microsoft Basic Data 的 slice）"
  exit 1
fi

if [ ! -x "$DIST_DISLOCKER" ]; then
  echo "错误：未找到 dislocker 产物：$DIST_DISLOCKER"
  echo "请先运行：scripts/build_dislocker.sh"
  exit 1
fi

# MacLockerHelper 定位：优先 debug，其次 release；都没有则即时构建一次。
HELPER=""
for candidate in "$ROOT_DIR/.build/debug/MacLockerHelper" "$ROOT_DIR/.build/release/MacLockerHelper"; do
  [ -x "$candidate" ] && HELPER="$candidate" && break
done
if [ -z "$HELPER" ]; then
  echo "提示：未找到已构建的 MacLockerHelper，执行 xcrun swift build --product MacLockerHelper ..."
  (cd "$ROOT_DIR" && xcrun swift build --product MacLockerHelper >/dev/null)
  HELPER="$ROOT_DIR/.build/debug/MacLockerHelper"
fi
[ -x "$HELPER" ] || { echo "错误：MacLockerHelper 构建后仍不可用"; exit 1; }

# ---------- 收集密码（不回显、不落盘、不进命令行参数） ----------
echo "即将对 $DEV 执行只读 E2E 验证。"
echo "说明：后续 sudo 需要你的登录密码（读取磁盘扇区需要 root 权限）；"
echo "      BitLocker 密码单独收集，仅存于本 shell 变量并经环境变量传给 dislocker。"
read -rs -p "BitLocker 密码: " PW
echo ""

# ---------- b. 魔数探测（sudo dd 512B → helper probe） ----------
TMPIMG="$(mktemp /tmp/maclocker-e2e-boot.XXXXXX)"
echo "[1/3] 读取引导扇区（sudo dd，仅需登录密码）..."
sudo dd if="$DEV" of="$TMPIMG" bs=512 count=1 status=none

echo "[2/3] BitLocker 魔数探测..."
PROBE_OUT="$("$HELPER" --self-test probe --image "$TMPIMG")"
rm -f "$TMPIMG"; TMPIMG=""
echo "  $PROBE_OUT"
if ! printf '%s\n' "$PROBE_OUT" | grep -q '"hasBitLockerSignature":true'; then
  echo "失败：该分区未检测到 BitLocker 签名（hasBitLockerSignature != true）。"
  exit 1
fi
echo "  已确认 BitLocker 签名。"

# ---------- c. dislocker 后台挂载 ----------
MP="/tmp/maclocker-e2e-$$"
mkdir -p "$MP"
echo "[3/3] dislocker 只读挂载（再次 sudo：访问块设备需要 root）..."
sudo env DISLOCKER_PASSWORD="$PW" "$DIST_DISLOCKER" -r -V "$DEV" -- "$MP" &
DIS_PID=$!

echo "  等待 $MP/dislocker-file（最多 ${POLL_TIMEOUT}s）..."
elapsed=0
while [ ! -e "$MP/dislocker-file" ]; do
  if ! kill -0 "$DIS_PID" 2>/dev/null; then
    echo "失败：dislocker 进程提前退出（密码可能不对，详见上方输出）。"
    exit 1
  fi
  if [ "$elapsed" -ge "$POLL_TIMEOUT" ]; then
    echo "失败：${POLL_TIMEOUT}s 内未出现 dislocker-file（密码可能不对）。"
    exit 1
  fi
  sleep 1
  elapsed=$((elapsed + 1))
done

# ---------- d. 结果判定 ----------
echo ""
echo "PASS：dislocker-file 已就绪：$MP/dislocker-file"
echo "后续手动挂载 NTFS（可选）："
echo "  sudo hdiutil attach -imagekey diskimage-class=CRawDiskImage -nobrowse $MP/dislocker-file"
