#!/bin/bash
#
# 影幕 Mac JAR 运行时桥接：首次安装 / 重新构建
#
# 运行时来自开源项目 Yingxia (jo32/tvbox-silicon)，GPL-3.0。
# 本脚本只在本机克隆并编译，不把第三方运行时二进制提交进仓库。
#
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
BRIDGE_ROOT="$ROOT_DIR/build/yingmu-bridge"
SOURCE_DIR="$ROOT_DIR/build/yingmu-runtime-src"
TOOLS_DIR="$ROOT_DIR/build/yingmu-runtime-tools"

mkdir -p "$BRIDGE_ROOT" "$TOOLS_DIR" "$ROOT_DIR/build"

if [[ -f "$BRIDGE_ROOT/host.jar" && -d "$BRIDGE_ROOT/lib" ]]; then
    echo "✅ 运行时已存在: $BRIDGE_ROOT"
    echo "   如需重建: rm -rf build/yingmu-bridge && $0"
    exit 0
fi

command -v git >/dev/null || { echo "❌ 需要 git"; exit 1; }
command -v curl >/dev/null || { echo "❌ 需要 curl"; exit 1; }

# JDK 17+（推荐 21）
if [[ -z "${JAVA_HOME:-}" ]]; then
    for v in 21 19 17; do
        if JAVA_HOME="$(/usr/libexec/java_home -v "$v" 2>/dev/null)"; then break; fi
    done
fi
if [[ -z "${JAVA_HOME:-}" || ! -x "$JAVA_HOME/bin/javac" ]]; then
    echo "❌ 未找到 JDK 17+。请安装 Temurin/Homebrew OpenJDK 后重试。"
    exit 1
fi
export JAVA_HOME
echo "☕ JAVA_HOME=$JAVA_HOME"

# Maven：优先 PATH，其次下载 3.9.9
MAVEN_BIN="${MAVEN_BIN:-$(command -v mvn || true)}"
if [[ -z "$MAVEN_BIN" ]]; then
    MAVEN_DIR="$TOOLS_DIR/apache-maven-3.9.9"
    if [[ ! -x "$MAVEN_DIR/bin/mvn" ]]; then
        echo "⬇️ 下载 Maven 3.9.9..."
        curl -fsSL -o "$TOOLS_DIR/maven.tar.gz" \
            https://archive.apache.org/dist/maven/maven-3/3.9.9/binaries/apache-maven-3.9.9-bin.tar.gz
        tar -xzf "$TOOLS_DIR/maven.tar.gz" -C "$TOOLS_DIR"
        rm -f "$TOOLS_DIR/maven.tar.gz"
    fi
    MAVEN_BIN="$MAVEN_DIR/bin/mvn"
fi
echo "📦 Maven: $MAVEN_BIN"

# Yingxia 运行时源码（浅克隆，放 build/ 下，不进 Git）
if [[ ! -f "$SOURCE_DIR/Runtime/JavaHost/pom.xml" ]]; then
    echo "⬇️ 克隆 Yingxia 运行时源码..."
    rm -rf "$SOURCE_DIR"
    git clone --depth 1 https://github.com/jo32/tvbox-silicon.git "$SOURCE_DIR"
fi

echo "🔨 编译 JavaHost（首次会下载依赖，可能需要几分钟）..."
cd "$SOURCE_DIR"
export MAVEN_BIN
./Scripts/build-java-host.sh

echo "📦 安装到 $BRIDGE_ROOT ..."
cp "$SOURCE_DIR/build/JavaHost/host.jar" "$BRIDGE_ROOT/host.jar"
rm -rf "$BRIDGE_ROOT/lib"
cp -R "$SOURCE_DIR/build/JavaHost/lib" "$BRIDGE_ROOT/lib"

echo ""
echo "✅ 影幕 Mac 桥接运行时安装完成"
echo "   运行: python3 scripts/yingmu_bridge/bridge.py --host 0.0.0.0 --port 9980"
echo "   局域网 IP: $(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo '<Mac IP>')"
