#!/bin/bash
# sign_setup.sh — 本机自签代码签名证书引导（T4.4）
#
# 幂等创建 CN=MacLocker Dev 的自签代码签名证书（RSA 2048，10 年），
# 导入登录钥匙串并添加信任，供 make_app.sh --identity "MacLocker Dev" 使用。

set -euo pipefail

CN="MacLocker Dev"
P12_PASS="maclocker"
WORKDIR="$(mktemp -d /tmp/maclocker-sign.XXXXXX)"
trap 'rm -rf "$WORKDIR"' EXIT

err() { echo "[sign_setup] ERROR: $*" >&2; exit 1; }
info() { echo "[sign_setup] $*"; }

cd "$(dirname "$0")/.."
REPO_ROOT="$(pwd)"

# ---------------------------------------------------------------
# 1. 幂等检查：已是有效 identity 则直接退出 0；
#    已导入但未信任则跳过生成/导入，仅补信任步骤
# ---------------------------------------------------------------
CERT_IN_KEYCHAIN=0
if security find-identity -v -p codesigning | grep -q "$CN"; then
  info "证书 \"${CN}\" 已是有效 codesigning identity，无需重复创建"
  security find-identity -v -p codesigning | grep "$CN"
  exit 0
elif security find-certificate -c "$CN" ~/Library/Keychains/login.keychain-db >/dev/null 2>&1; then
  info "证书 \"${CN}\" 已在钥匙串但未受信任，跳过生成/导入，直接补信任"
  CERT_IN_KEYCHAIN=1
fi

# ---------------------------------------------------------------
# 2. openssl 生成自签证书（RSA 2048 / 10 年 / codeSigning 扩展）
# ---------------------------------------------------------------
CERT_PEM="${WORKDIR}/${CN}.cert.pem"
KEY_PEM="${WORKDIR}/${CN}.key.pem"
P12="${WORKDIR}/${CN}.p12"
SUBJECT="/CN=${CN}/O=MacLocker"

if [[ "$CERT_IN_KEYCHAIN" == "1" ]]; then
  # 证书已在钥匙串，导出 PEM 供信任步骤使用
  security find-certificate -c "$CN" -p ~/Library/Keychains/login.keychain-db > "$CERT_PEM"
  info "已从钥匙串导出证书 PEM"
else

ADDExtendedArgs=(
  -addext "keyUsage=digitalSignature"
  -addext "extendedKeyUsage=codeSigning"
  -addext "basicConstraints=CA:FALSE"
)

info "openssl 生成 RSA 2048 私钥 + 自签证书（10 年）"
if openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
     -keyout "$KEY_PEM" -out "$CERT_PEM" -subj "$SUBJECT" \
     "${ADDExtendedArgs[@]}" 2>/dev/null; then
  info "使用 openssl -addext 方式生成成功"
else
  # LibreSSL 旧版不支持 -addext，退回 config 文件方式
  info "openssl -addext 不可用，改用 config 文件方式"
  cat > "${WORKDIR}/openssl.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_req
prompt = no

[dn]
CN = MacLocker Dev
O = MacLocker

[v3_req]
keyUsage = digitalSignature
extendedKeyUsage = codeSigning
basicConstraints = CA:FALSE
EOF
  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$KEY_PEM" -out "$CERT_PEM" -subj "$SUBJECT" \
    -config "${WORKDIR}/openssl.cnf" 2>/dev/null || err "openssl 生成证书失败"
fi

# ---------------------------------------------------------------
# 3. 打包 p12 并导入登录钥匙串
# ---------------------------------------------------------------
info "导出 p12（密码: ${P12_PASS}）"
# 兼容链：新版 OpenSSL/LibreSSL 默认用 AES-256 p12 加密，macOS security import
# 会报 "MAC verification failed"，必须用 3DES/SHA1 的 legacy 格式导出。
# 1) OpenSSL 3.x+: -legacy
# 2) LibreSSL:     -certpbe/-keypbe 3DES + -macalg sha1
if openssl pkcs12 -export -out "$P12" \
     -inkey "$KEY_PEM" -in "$CERT_PEM" \
     -passout "pass:${P12_PASS}" 2>/dev/null \
  && security import "$P12" -k ~/Library/Keychains/login.keychain-db \
       -P "$P12_PASS" -T /usr/bin/codesign 2>/dev/null; then
  info "默认 p12 导出即兼容，已导入"
else
  rm -f "$P12"
  if openssl pkcs12 -export -legacy -out "$P12" \
       -inkey "$KEY_PEM" -in "$CERT_PEM" \
       -passout "pass:${P12_PASS}" 2>/dev/null; then
    info "使用 OpenSSL -legacy 导出"
  elif openssl pkcs12 -export -out "$P12" \
       -inkey "$KEY_PEM" -in "$CERT_PEM" \
       -passout "pass:${P12_PASS}" \
       -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 2>/dev/null; then
    info "使用 LibreSSL 3DES/SHA1 导出"
  else
    err "p12 导出失败（无可用兼容算法）"
  fi
  security import "$P12" -k ~/Library/Keychains/login.keychain-db \
    -P "$P12_PASS" -T /usr/bin/codesign || err "security import 失败"
fi
fi  # CERT_IN_KEYCHAIN else 分支结束

# ---------------------------------------------------------------
# 4. 信任设置：优先用户域 add-trusted-cert（通常免 sudo）
#    注意：某些 macOS 版本会弹 SecurityAgent GUI 确认框并阻塞等待，
#    这里加 90s 超时，超时/失败时给出确切手动命令并保留证书文件。
# ---------------------------------------------------------------
info "添加用户域代码签名信任（add-trusted-cert，无需 sudo）"
security add-trusted-cert -p codeSign "$CERT_PEM" >/dev/null 2>&1 &
ADDPID=$!
TRUSTED=0
for _ in $(seq 1 90); do
  if ! kill -0 "$ADDPID" 2>/dev/null; then
    TRUSTED=1
    break
  fi
  sleep 1
done
if kill -0 "$ADDPID" 2>/dev/null; then
  kill "$ADDPID" 2>/dev/null || true
  wait "$ADDPID" 2>/dev/null || true
  TRUSTED=0
  echo "--------------------------------------------------------------" >&2
  echo "[sign_setup] WARN: add-trusted-cert 等待 GUI 确认超时（90s）" >&2
elif [[ "$TRUSTED" == "1" ]]; then
  wait "$ADDPID" 2>/dev/null || TRUSTED=0
  [[ "$TRUSTED" == "1" ]] && info "信任设置成功（用户域）"
fi

if [[ "$TRUSTED" != "1" ]]; then
  CERT_SAVE="${REPO_ROOT}/build/${CN}.cert.pem"
  mkdir -p "${REPO_ROOT}/build"
  cp "$CERT_PEM" "$CERT_SAVE"
  echo "--------------------------------------------------------------" >&2
  echo "[sign_setup] WARN: 自动信任未完成，证书已保存到: ${CERT_SAVE}" >&2
  echo "请手动执行以下命令之一（执行后重跑本脚本验证）：" >&2
  echo "  1) security add-trusted-cert -d -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db \"${CERT_SAVE}\"" >&2
  echo "     （管理员域，需 sudo；输入密码后在弹窗中点「始终允许」）" >&2
  echo "  2) 打开「钥匙串访问」→ 登录 → 找到 \"${CN}\" → 显示简介 → 信任 →" >&2
  echo "     「代码签名」选「始终信任」（会要求输入登录密码）" >&2
  echo "--------------------------------------------------------------" >&2
fi

# ---------------------------------------------------------------
# 5. 验证
# ---------------------------------------------------------------
if security find-identity -v -p codesigning | grep -q "$CN"; then
  info "验证通过：codesigning identity 已可用"
  security find-identity -v -p codesigning | grep "$CN"
  exit 0
else
  err "证书已导入但未被识别为有效 codesigning identity（通常因信任设置未完成，按上面提示手动补一步后重跑本脚本）"
fi
