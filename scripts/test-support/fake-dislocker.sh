#!/bin/bash
# fake-dislocker.sh —— E2E stub：模拟 dislocker 生命周期（zsh/bash 兼容）。
# 用法：fake-dislocker.sh -r -V <device> -u -- <mountpoint>
# 参数解析宽松：最后一个参数为挂载点（不吞含空格路径）。
# 行为：在挂载点下创建 dislocker-file（内容 "stub"）；把 DISLOCKER_PASSWORD 与
# 完整 argv 写入 <mountpoint>/.stub-audit（PASSWORD=... / ARGV=...）；
# 然后无限 sleep 循环。收到 SIGTERM：删除两个文件后 exit 0。
# 任何文件写失败（如挂载点不可写/父目录不存在）静默继续 sleep。
set -u

# 切断与测试进程的 stdio 管道：避免 SIGKILL 清理时留下的 sleep 孤儿
# 持有管道写端导致 swift-test 等待 EOF 永久阻塞。
exec </dev/null >/dev/null 2>&1

# 挂载点 = 最后一个位置参数（bash/zsh 兼容写法）
eval "mountpoint=\${$#}"

dislocker_file="$mountpoint/dislocker-file"
audit_file="$mountpoint/.stub-audit"
sleep_pid=""

cleanup() {
    [ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null
    rm -f "$dislocker_file" "$audit_file" 2>/dev/null
    exit 0
}
trap cleanup TERM INT HUP

# 审计文件：PASSWORD 行 + 完整 ARGV 行（写失败静默——供超时用例）
{
    printf 'PASSWORD=%s\n' "${DISLOCKER_PASSWORD-}"
    printf 'ARGV=%s\n' "$*"
} >"$audit_file" 2>/dev/null || true

# dislocker-file：stub 就绪标志
printf 'stub\n' >"$dislocker_file" 2>/dev/null || true

# 无限循环：sleep 放后台 + wait，保证 SIGTERM 立即打断并触发 trap
while :; do
    sleep 3600 &
    sleep_pid=$!
    wait "$sleep_pid"
done
