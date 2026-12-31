#!/usr/bin/env bash
#
#  sync_lc_core.sh
#  一键拉取官方 LiveContainer 最新源码、编译核心沙盒内核并同步至 Gnoix/Frameworks/
#
#  用法:
#    ./scripts/sync_lc_core.sh          # 默认检出 LC_CORE_VERSION.txt 记录的提交并编译（保证二进制与源码一致）
#    ./scripts/sync_lc_core.sh --latest # 拉取官方最新提交并编译
#    ./scripts/sync_lc_core.sh --local  # 跳过 git pull，直接用本地 Vendor/LiveContainer 重新编译同步
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
LC_DIR="$PROJECT_ROOT/Vendor/LiveContainer"
LC_REPO="https://github.com/LiveContainer/LiveContainer.git"
DERIVED_DATA="/tmp/LC_Core_DerivedData"
FRAMEWORKS_DIR="$PROJECT_ROOT/Frameworks"

SKIP_PULL=0
USE_LATEST=0
case "${1:-}" in
    --local) SKIP_PULL=1 ;;
    --latest) USE_LATEST=1 ;;
esac

echo "=========================================="
echo "🔄 Gnoix ⇄ LiveContainer 官方内核一键同步"
echo "=========================================="

mkdir -p "$PROJECT_ROOT/Vendor" "$FRAMEWORKS_DIR"

# 1. 拉取或更新官方 LiveContainer 源码
if [[ ! -d "$LC_DIR/.git" ]]; then
    echo "📥 [1/4] 首次克隆官方 LiveContainer 仓库..."
    git clone --depth 1 "$LC_REPO" "$LC_DIR"
fi

if [[ "$SKIP_PULL" -eq 0 ]]; then
    if [[ "$USE_LATEST" -eq 1 ]]; then
        echo "📥 [1/4] 正在拉取官方 LiveContainer 最新提交..."
        git -C "$LC_DIR" fetch --depth 1 origin
        DEFAULT_BRANCH="$(git -C "$LC_DIR" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||' || echo main)"
        git -C "$LC_DIR" reset --hard "origin/$DEFAULT_BRANCH"
    else
        PIN_SHA=""
        if [[ -f "$FRAMEWORKS_DIR/LC_CORE_VERSION.txt" ]]; then
            PIN_SHA="$(awk '/^Commit:/ {print $2; exit}' "$FRAMEWORKS_DIR/LC_CORE_VERSION.txt")"
        fi
        if [[ -n "$PIN_SHA" ]]; then
            echo "📌 [1/4] 检出 LC_CORE_VERSION.txt 记录的提交 $PIN_SHA（AGPL 源码对应）..."
            if ! git -C "$LC_DIR" cat-file -e "${PIN_SHA}^{commit}" 2>/dev/null; then
                git -C "$LC_DIR" fetch --depth 1 origin "$PIN_SHA" || true
            fi
            if git -C "$LC_DIR" cat-file -e "${PIN_SHA}^{commit}" 2>/dev/null; then
                git -C "$LC_DIR" checkout --detach "$PIN_SHA"
            else
                echo "⚠️ 无法获取 $PIN_SHA，回退到官方默认分支最新提交"
                git -C "$LC_DIR" fetch --depth 1 origin
                DEFAULT_BRANCH="$(git -C "$LC_DIR" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||' || echo main)"
                git -C "$LC_DIR" reset --hard "origin/$DEFAULT_BRANCH"
            fi
        else
            echo "📥 [1/4] 未找到版本记录，拉取官方最新提交..."
            git -C "$LC_DIR" fetch --depth 1 origin
            DEFAULT_BRANCH="$(git -C "$LC_DIR" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||' || echo main)"
            git -C "$LC_DIR" reset --hard "origin/$DEFAULT_BRANCH"
        fi
    fi
else
    echo "⏭️ [1/4] 跳过 git pull，使用本地 Vendor/LiveContainer"
fi

# 2. 初始化/更新官方子模块 (fishhook, litehook) 及 OpenSSL.xcframework
echo "📦 [2/4] 正在同步子模块与编译依赖..."
git -C "$LC_DIR" submodule update --init --recursive --depth 1

if [[ -f "$LC_DIR/.github/prepare_dependencies.sh" && ! -d "$LC_DIR/Dependencies/OpenSSL.xcframework" ]]; then
    echo "📥 正在准备官方 OpenSSL.xcframework..."
    (
        cd "$LC_DIR"
        sh .github/prepare_dependencies.sh
    )
fi

LC_SHA="$(git -C "$LC_DIR" rev-parse --short HEAD)"
LC_DATE="$(git -C "$LC_DIR" log -1 --format=%ci)"
LC_MSG="$(git -C "$LC_DIR" log -1 --format=%s)"
echo "📌 目标官方内核版本: $LC_SHA ($LC_DATE)"
echo "   Commit: $LC_MSG"

# 2.1 同步官方容器 UI 本地化文案到 Gnoix 的 Localizable.xcstrings（只增不覆盖）
if [[ -f "$PROJECT_ROOT/scripts/merge_lc_localization.py" ]]; then
    echo "🌐 正在合并官方 LiveContainer 容器 UI 本地化文案..."
    python3 "$PROJECT_ROOT/scripts/merge_lc_localization.py"
fi

# 3. 编译官方 LiveContainer 核心产物 (Release arm64, 免签名)
echo "🔨 [3/4] 正在编译官方 LiveContainer 核心框架与加载器..."
rm -rf "$DERIVED_DATA"
xcodebuild build \
    -project "$LC_DIR/LiveContainer.xcodeproj" \
    -scheme LiveContainer \
    -configuration Release \
    -sdk iphoneos \
    -arch arm64 \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    2>&1 | tail -n 25

PRODUCTS_DIR="$DERIVED_DATA/Build/Products/Release-iphoneos"
LC_APP="$PRODUCTS_DIR/LiveContainer.app"
LC_FW="$LC_APP/Frameworks"

if [[ ! -d "$LC_FW/LiveContainerShared.framework" ]]; then
    echo "❌ 编译产物缺失: $LC_FW/LiveContainerShared.framework"
    exit 1
fi

# 4. 同步全部核心内核二进制至 Gnoix/Frameworks/
echo "📥 [4/4] 正在同步官方内核至 $FRAMEWORKS_DIR..."

sync_framework() {
    local name="$1"
    if [[ -d "$LC_FW/$name" ]]; then
        rm -rf "$FRAMEWORKS_DIR/$name"
        cp -R "$LC_FW/$name" "$FRAMEWORKS_DIR/$name"
        echo "  ✓ [framework] $name"
    fi
}

sync_dylib() {
    local name="$1"
    if [[ -f "$LC_FW/$name" ]]; then
        cp -f "$LC_FW/$name" "$FRAMEWORKS_DIR/$name"
        echo "  ✓ [dylib]     $name ($(stat -f%z "$FRAMEWORKS_DIR/$name") bytes)"
    fi
}

sync_framework "LiveContainerShared.framework"
sync_framework "CydiaSubstrate.framework"
# 说明：官方 LiveContainerSwiftUI 不再以预编译 framework 形式嵌入；
# Gnoix 的 LCContainerModule target 会直接编译 Vendor/LiveContainer/LiveContainerSwiftUI 源码，
# 避免手工维护分叉，并保证上游 UI/逻辑更新后可直接同步生效。
sync_dylib "TweakLoader.dylib"
if [[ -f "$LC_FW/ZSign.dylib" ]]; then
    sync_dylib "ZSign.dylib"
elif [[ -f "$FRAMEWORKS_DIR/ZSign.dylib" ]]; then
    rm -f "$FRAMEWORKS_DIR/ZSign.dylib"
    echo "  - [removed]   ZSign.dylib（上游已切换为 Security.framework 签名器）"
fi
sync_dylib "TestJITLess.dylib"

cat > "$FRAMEWORKS_DIR/LC_CORE_VERSION.txt" <<EOF
LiveContainer Upstream Core Sync
Commit: $LC_SHA
Date:   $LC_DATE
Title:  $LC_MSG
Synced: $(date '+%Y-%m-%d %H:%M:%S %z')
EOF

echo "=========================================="
echo "✅ 官方 LiveContainer 内核同步完成 ($LC_SHA)！"
echo "   版本记录: Frameworks/LC_CORE_VERSION.txt"
echo "   下一步: 直接执行 ./build.sh build / ./build.sh ipa 即可编译内置 LCContainerModule 容器模块。"
echo "=========================================="
