#!/usr/bin/env bash
set -euo pipefail

# 可复现构建 Gnoix 内置网络代理内核（Libbox.xcframework）及轻量二进制规则集（geosite-cn.srs / geoip-cn.srs）
# 上游源码：https://github.com/SagerNet/sing-box（GNU GPL-3.0 + §7(e)）

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FRAMEWORKS_DIR="$ROOT_DIR/Frameworks"
RESOURCES_DIR="$ROOT_DIR/GnoixProxyTunnel/Resources"
LICENSES_DIR="$ROOT_DIR/Licenses"

SINGBOX_REPO="https://github.com/SagerNet/sing-box.git"
SINGBOX_TAG="v1.13.21"
SINGBOX_COMMIT="628cb31ffa79cffffd34c2f9cde6cae044e4fc12"
GOMOBILE_MODULE="github.com/sagernet/gomobile/cmd/gomobile@v0.1.12"
GOBIND_MODULE="github.com/sagernet/gomobile/cmd/gobind@v0.1.12"

# 仅保留 iOS 代理核心所需特性，彻底剔除 Tailscale / WireGuard / gVisor / NaiveProxy / ACME / DHCP 等组件以控制 Extension 内存 (<50MB)；
# 注：sing-box v1.13 daemon.StartedService / box.New 内部强制创建 clashServer，必须包含 with_clash_api（不配置 external_controller 即不会监听端口）
LIBBOX_TAGS="with_quic,with_utls,with_clash_api,with_low_memory,badlinkname,tfogo_checklinkname0,grpcnotrace"
LIBBOX_TARGET="ios/arm64"

BUILD_TMP="${LIBBOX_BUILD_DIR:-/tmp/gnoix_libbox_build}"
SRC_DIR="$BUILD_TMP/sing-box"
OUT_XCFW="$FRAMEWORKS_DIR/Libbox.xcframework"
VERSION_FILE="$FRAMEWORKS_DIR/LIBBOX_VERSION.txt"

if ! command -v go >/dev/null 2>&1; then
    echo "❌ 未检测到 go 工具链，请先运行: brew install go" >&2
    exit 1
fi

export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
export GOPROXY="${GOPROXY:-https://goproxy.cn,https://proxy.golang.org,direct}"
GO_BIN_DIR="$(go env GOPATH)/bin"
export PATH="$GO_BIN_DIR:$PATH"

echo "ℹ️ Go 版本: $(go version)"
echo "ℹ️ 锁定 sing-box 版本: $SINGBOX_TAG ($SINGBOX_COMMIT)"
echo "ℹ️ Build Tags: $LIBBOX_TAGS"

# 1. 安装/确认 SagerNet gomobile 与 gobind
echo "🔧 安装 SagerNet gomobile / gobind..."
go install -v "$GOMOBILE_MODULE"
go install -v "$GOBIND_MODULE"
gomobile init

# 2. 获取锁定提交的上游源码
mkdir -p "$BUILD_TMP"
if [[ ! -d "$SRC_DIR/.git" ]]; then
    git clone --filter=blob:none --no-checkout "$SINGBOX_REPO" "$SRC_DIR"
fi
cd "$SRC_DIR"
git fetch --depth=1 origin "$SINGBOX_COMMIT"
git checkout --force "$SINGBOX_COMMIT"

ACTUAL_COMMIT="$(git rev-parse HEAD)"
if [[ "$ACTUAL_COMMIT" != "$SINGBOX_COMMIT" ]]; then
    echo "❌ Commit 校验失败: 期望 $SINGBOX_COMMIT 实际 $ACTUAL_COMMIT" >&2
    exit 1
fi

# 3. 同步许可证原文
mkdir -p "$LICENSES_DIR"
cp -f "$SRC_DIR/LICENSE" "$LICENSES_DIR/GPL-3.0-sing-box.txt"

# 4. 使用 gomobile 构建 ios/arm64 Libbox.xcframework
OUT_TMP_XCFW="$BUILD_TMP/Libbox.xcframework"
rm -rf "$OUT_TMP_XCFW"
LDFLAGS="-X github.com/sagernet/sing-box/constant.Version=${SINGBOX_TAG#v} -X internal/godebug.defaultGODEBUG=multipathtcp=0 -s -w -buildid= -checklinkname=0"

echo "🔨 正在编译 Libbox.xcframework ($LIBBOX_TARGET)..."
gomobile bind -v \
    -target "$LIBBOX_TARGET" \
    -libname=box \
    -o "$OUT_TMP_XCFW" \
    -trimpath \
    -buildvcs=false \
    -ldflags "$LDFLAGS" \
    -tags "$LIBBOX_TAGS" \
    ./experimental/libbox

mkdir -p "$FRAMEWORKS_DIR"
rm -rf "$OUT_XCFW"
mv "$OUT_TMP_XCFW" "$OUT_XCFW"

# 5. 下载精简二进制规则集 (.srs) 到扩展资源目录
mkdir -p "$RESOURCES_DIR"
echo "📥 下载精简二进制规则集 geosite-cn.srs 与 geoip-cn.srs..."
curl -fsSL "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs" -o "$RESOURCES_DIR/geosite-cn.srs"
curl -fsSL "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs" -o "$RESOURCES_DIR/geoip-cn.srs"

GEOSITE_HEAD="$(git -C "$BUILD_TMP" ls-remote https://github.com/SagerNet/sing-geosite.git refs/heads/rule-set 2>/dev/null | awk '{print $1}' || true)"
GEOIP_HEAD="$(git -C "$BUILD_TMP" ls-remote https://github.com/SagerNet/sing-geoip.git refs/heads/rule-set 2>/dev/null | awk '{print $1}' || true)"

LIB_BIN="$OUT_XCFW/ios-arm64/Libbox.framework/Libbox"
LIB_SHA256="$(shasum -a 256 "$LIB_BIN" | awk '{print $1}')"
GEOSITE_SHA256="$(shasum -a 256 "$RESOURCES_DIR/geosite-cn.srs" | awk '{print $1}')"
GEOIP_SHA256="$(shasum -a 256 "$RESOURCES_DIR/geoip-cn.srs" | awk '{print $1}')"

cat > "$VERSION_FILE" <<EOF
upstream_repo=$SINGBOX_REPO
upstream_tag=$SINGBOX_TAG
upstream_commit=$SINGBOX_COMMIT
license=GNU GPL-3.0-or-later (with Additional Terms under Section 7)
gomobile=$GOMOBILE_MODULE
gobind=$GOBIND_MODULE
go_version=$(go version)
target=$LIBBOX_TARGET
build_tags=$LIBBOX_TAGS
libbox_binary_sha256=$LIB_SHA256
geosite_cn_commit=${GEOSITE_HEAD:-unknown}
geosite_cn_sha256=$GEOSITE_SHA256
geoip_cn_commit=${GEOIP_HEAD:-unknown}
geoip_cn_sha256=$GEOIP_SHA256
EOF

echo "✅ 构建完成:"
echo "  Libbox: $OUT_XCFW ($(du -sh "$OUT_XCFW" | awk '{print $1}'))"
echo "  Binary type: $(file "$LIB_BIN")"
echo "  geosite-cn.srs: $(du -h "$RESOURCES_DIR/geosite-cn.srs" | awk '{print $1}')"
echo "  geoip-cn.srs:   $(du -h "$RESOURCES_DIR/geoip-cn.srs" | awk '{print $1}')"
echo "  Version pin:    $VERSION_FILE"
