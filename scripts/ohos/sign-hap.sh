#!/usr/bin/env bash
# 用 hap-sign-tool 给 Night-Reader (Nreader) 的 HAP 签名
#
# 用法：
#   ./sign-hap.sh <unsigned.hap> [out-signed.hap]
#
# 环境变量（CI 由 secrets 解码写入临时目录后传入）：
#   SIGN_DIR       签名材料目录（含 keystore.p12 / release.cer / release.p7b）
#   CLT_HOME       Command Line Tools 根目录（默认 /d/fo/command-line-tools）
#   KEY_ALIAS      证书别名（默认 nreader）
#   KEY_PWD        私钥密码
#   STORE_PWD      密钥库密码（默认同 KEY_PWD）

set -euo pipefail

IN=${1:?用法: ./sign-hap.sh <unsigned.hap> [out-signed.hap]}
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIGN_DIR=${SIGN_DIR:-$HERE/signing}
CLT_HOME=${CLT_HOME:-/d/fo/command-line-tools}
KEY_ALIAS=${KEY_ALIAS:-nreader}

OUT=${2:-${IN%-unsigned.hap}-signed.hap}
[ "$OUT" = "$IN" ] && OUT="${IN%.hap}-signed.hap"

TOOL="$CLT_HOME/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"
[ -f "$TOOL" ] || { echo "找不到 $TOOL"; exit 1; }
command -v java >/dev/null 2>&1 || { echo "找不到 java（需要 JDK 17+）"; exit 1; }

STORE_FILE=${STORE_FILE:-$SIGN_DIR/keystore.p12}
CERT_FILE=${CERT_FILE:-$SIGN_DIR/release.cer}
PROFILE_FILE=${PROFILE_FILE:-$SIGN_DIR/release.p7b}
for f in "$STORE_FILE" "$CERT_FILE" "$PROFILE_FILE" "$IN"; do
  [ -f "$f" ] || { echo "缺少文件: $f"; exit 1; }
done

[ -n "${KEY_PWD:-}" ] || { echo "缺少签名密码：设置 KEY_PWD"; exit 1; }
[ -n "${STORE_PWD:-}" ] || STORE_PWD="$KEY_PWD"

echo "== 签名 $(basename "$IN") =="
VDIR="$(mktemp -d)"
trap 'rm -rf "$VDIR"' EXIT
rm -f "$OUT"
if ! java -jar "$TOOL" sign-app \
  -keyAlias "$KEY_ALIAS" \
  -signAlg "SHA256withECDSA" \
  -mode "localSign" \
  -appCertFile "$CERT_FILE" \
  -profileFile "$PROFILE_FILE" \
  -inFile "$IN" \
  -keystoreFile "$STORE_FILE" \
  -outFile "$OUT" \
  -keyPwd "$KEY_PWD" \
  -keystorePwd "$STORE_PWD" > "$VDIR/sign.log" 2>&1; then
  echo "签名工具执行失败"
  exit 1
fi
[ -s "$OUT" ] || { echo "签名失败，没有产出有效文件 $OUT"; exit 1; }

echo "== 校验签名 =="
if ! java -jar "$TOOL" verify-app -inFile "$OUT" \
     -outCertChain "$VDIR/chain.cer" -outProfile "$VDIR/profile.p7b" > "$VDIR/verify.log" 2>&1; then
  cat "$VDIR/verify.log"
  echo "签名校验命令执行失败"
  exit 1
fi
if ! grep -q "Verify success" "$VDIR/verify.log"; then
  cat "$VDIR/verify.log"
  echo "签名校验失败"
  exit 1
fi
echo "签名校验通过"

ls -lh "$OUT"
