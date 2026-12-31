#!/bin/bash

# Gnoix iOS应用构建脚本
# 使用方法: ./build.sh [clean|build|run|test]

set -euo pipefail

PROJECT_NAME="Gnoix"
SCHEME_NAME="Gnoix"
DESTINATION="generic/platform=iOS"
RUN_DEVICE_NAME="iPhone 16"
WORKSPACE_PATH="${PROJECT_NAME}.xcworkspace"
BUILD_CONFIGURATION="${BUILD_CONFIGURATION:-Release}"

DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-/tmp/Gnoix_DerivedData}"

# -----------------------------------------------------------------------------
# 🛡️ 官方发布标识绝对隔离机制：
# 无论开发者本地在 Xcode 中如何配置证书、无论 project.pbxproj 中是否被填入了
# 个人的 Bundle ID 或 Team ID，打包发布脚本打出的发布包始终强制锁定为官方中立标识 cn.oily.gnoix！
# 绝不从 Xcode 工程读取带个人 Team ID 的临时标识，绝不泄露开发者个人签名信息！
# -----------------------------------------------------------------------------
OFFICIAL_RELEASE_BUNDLE_ID="cn.oily.gnoix"
TARGET_BUNDLE_ID="${BUNDLE_ID_OVERRIDE:-$OFFICIAL_RELEASE_BUNDLE_ID}"

resolve_build_settings() {
    local settings
    settings="$(xcodebuild -showBuildSettings -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -configuration "$BUILD_CONFIGURATION" -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA_PATH" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" 2>/dev/null)"

    APP_BUNDLE_ID="$(echo "$settings" | awk -F' = ' '/PRODUCT_BUNDLE_IDENTIFIER = / {print $2; exit}')"
    BUILT_PRODUCTS_DIR="$(echo "$settings" | awk -F' = ' '/BUILT_PRODUCTS_DIR = / {print $2; exit}')"
    FULL_PRODUCT_NAME="$(echo "$settings" | awk -F' = ' '/FULL_PRODUCT_NAME = / {print $2; exit}')"
    APP_PATH="${BUILT_PRODUCTS_DIR}/${FULL_PRODUCT_NAME}"

    if [[ -z "${APP_BUNDLE_ID:-}" || -z "${APP_PATH:-}" ]]; then
        echo "❌ 无法解析构建产物信息，请检查 Scheme/Workspace 配置"
        exit 1
    fi
}

echo "🎬 Gnoix iOS应用构建脚本"
echo "================================"

case "${1:-ipa}" in
    "clean")
        echo "🧹 清理项目..."
        xcodebuild clean -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -derivedDataPath "$DERIVED_DATA_PATH"
        echo "✅ 清理完成"
        ;;
    "build")
        echo "🔨 构建项目..."
        xcodebuild build -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -configuration "$BUILD_CONFIGURATION" -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA_PATH" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
        echo "✅ 构建完成"
        ;;
    "quick")
        echo "⚡ 快速构建项目 (Debug 增量模式)..."
        xcodebuild build -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -configuration "Debug" -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA_PATH" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
        echo "✅ 快速构建完成"
        ;;
    "ipa")
        echo "📦 构建并打包 IPA (配置: $BUILD_CONFIGURATION)..."
        # 一次性构建整个 Scheme，Xcode 会天然自动构建并内嵌完整的 PlugIns/LiveProcess.appex
        xcodebuild build -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -configuration "$BUILD_CONFIGURATION" -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA_PATH" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
        resolve_build_settings
        if [[ ! -d "$APP_PATH" ]]; then
            echo "❌ 构建产物不存在: $APP_PATH"
            exit 1
        fi
        
        OUTPUT_DIR="./build_output"
        IPA_PATH="./Gnoix.ipa"
        rm -rf "$OUTPUT_DIR" "$IPA_PATH"
        mkdir -p "$OUTPUT_DIR/Payload"
        cp -R "$APP_PATH" "$OUTPUT_DIR/Payload/"

        # 按需下载的 VPN 扩展组件（GnoixProxyTunnel.appex）不再内置进主 IPA：
        # 先暂存到临时目录，最终打包为 dist/plugins/GnoixVPNExtension.zip 单独分发。
        VPN_EXT_STAGE="$(mktemp -d)"
        trap 'if [[ -n "${VPN_EXT_STAGE:-}" ]]; then rm -rf "$VPN_EXT_STAGE"; fi' EXIT

        # 剔除随 Xcode 文件系统同步组 (fileSystemSynchronizedGroups) 误打包进 App 的开发笔记与系统垃圾文件，
        # 避免 OPTIMIZATION_TODO.md / README.md / .DS_Store 之类内容随 IPA 分发给用户
        find "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}" -name "*.md" -type f -delete 2>/dev/null || true
        find "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}" -name ".DS_Store" -type f -delete 2>/dev/null || true

        # 📐 可选：把 Mach-O 的 LC_BUILD_VERSION.sdk 提升到指定版本，用于 iPhone Duo 大画布自适应
        #
        # 原理：iOS 依据「主可执行文件 LC_BUILD_VERSION.sdk」判断这个 App 是否按新 SDK 运行。
        # 当前 Xcode 只有 iOS 26.2 SDK，编出来的包 sdk 字段就是 26.2，在 iOS 27 的 Duo 上会被
        # letterbox 到兼容画布（拿不到折叠大屏）；Apple 自家/新 SDK 构建的 App（例如 LiveContainer
        # 的正式构建）字段是 27.x，所以天然自适应。
        #
        # 这与之前那种「运行时 hook dyld 版本表」的做法不同：这里只是静态改一个构建字段，
        # 在任何签名之前完成，不污染运行时状态，也不会牵连其他 SDK 行为判定。
        #
        # 用法: DUO_SDK=27.2 ./build.sh ipa
        # 不带该变量则保持原样（普通 iPhone 行为完全不变）。
        if [[ -n "${DUO_SDK:-}" ]]; then
            echo "📐 提升 Mach-O SDK 版本至 iOS ${DUO_SDK} (iPhone Duo 大画布自适应)..."
            for duo_bin in \
                "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/${FULL_PRODUCT_NAME%.app}" \
                "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/LiveProcess.appex/LiveProcess"; do
                [[ -f "$duo_bin" ]] || continue
                if vtool -set-build-version 2 16.0 "$DUO_SDK" -replace -output "$duo_bin" "$duo_bin" >/dev/null 2>&1; then
                    echo "  ✓ $(basename "$duo_bin") → sdk ${DUO_SDK} ($(vtool -show-build "$duo_bin" 2>/dev/null | awk '/sdk /{print $2; exit}'))"
                else
                    echo "  ⚠️ $(basename "$duo_bin") SDK 字段提升失败，保持原样"
                fi
            done
        fi

        # 确保 LiveProcess.appex 位于 PlugIns 目录 (若 Scheme 未勾选 Embed 则从 Products 目录补全)
        if [[ ! -d "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/LiveProcess.appex" ]]; then
            if [[ -d "${BUILT_PRODUCTS_DIR}/LiveProcess.appex" ]]; then
                echo "🧩 补全内嵌 LiveProcess.appex..."
                mkdir -p "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns"
                cp -R "${BUILT_PRODUCTS_DIR}/LiveProcess.appex" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/"
            fi
        fi
        
        # 强制修正主 App Info.plist 的 CFBundleIdentifier 为纯净的 cn.oily.Gnoix，版本号与 Build 号动态读取同步
        if [[ -f "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" ]]; then
            BUILT_PLIST="$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist"
            TARGET_APP_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "Gnoix/Info.plist" 2>/dev/null || echo "")
            TARGET_APP_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "Gnoix/Info.plist" 2>/dev/null || echo "")
            if [[ -z "$TARGET_APP_VER" || "$TARGET_APP_VER" == *'$('* ]]; then
                TARGET_APP_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$BUILT_PLIST" 2>/dev/null || echo "1.1.5")
            fi
            if [[ -z "$TARGET_APP_BUILD" || "$TARGET_APP_BUILD" == *'$('* ]]; then
                TARGET_APP_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$BUILT_PLIST" 2>/dev/null || echo "1")
            fi
            /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $TARGET_BUNDLE_ID" "$BUILT_PLIST" 2>/dev/null || true
            /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TARGET_APP_VER" "$BUILT_PLIST" 2>/dev/null || true
            /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $TARGET_APP_BUILD" "$BUILT_PLIST" 2>/dev/null || true

            # 保持全屏现代启动屏 LaunchScreenHost，严格保留 LSRequiresIPhoneOS 保障客态 iPhone 应用兼容性
            /usr/libexec/PlistBuddy -c "Set :UILaunchStoryboardName LaunchScreenHost" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || \
            /usr/libexec/PlistBuddy -c "Add :UILaunchStoryboardName string LaunchScreenHost" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || true
            /usr/libexec/PlistBuddy -c "Delete :UILaunchScreen" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || true
            /usr/libexec/PlistBuddy -c "Set :LSRequiresIPhoneOS true" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || \
            /usr/libexec/PlistBuddy -c "Add :LSRequiresIPhoneOS bool true" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || true
            
            # 提取主二进制并计算唯一构建哈希注入 Info.plist，供客户端 100% 精准识别测试版更新
            MAIN_EXEC="$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/${FULL_PRODUCT_NAME%.app}"
            if [[ -f "$MAIN_EXEC" ]]; then
                BUILD_SHA=$(shasum -a 256 "$MAIN_EXEC" 2>/dev/null | awk '{print $1}' || echo "")
                if [[ -n "$BUILD_SHA" ]]; then
                    /usr/libexec/PlistBuddy -c "Set :GnoixBuildSHA256 $BUILD_SHA" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || \
                    /usr/libexec/PlistBuddy -c "Add :GnoixBuildSHA256 string $BUILD_SHA" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || true
                    echo "🔒 成功注入主二进制构建哈希: ${BUILD_SHA:0:16}..."
                fi
            fi
        fi
        
        # 确保动态库 Framework 嵌入到 App Bundle 中 (移除 Headers 避免符号链接递归与体积暴增)
        mkdir -p "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks"
        if [[ -d "Frameworks/OpenSSL.framework" ]]; then
            echo "📥 嵌入 OpenSSL.framework..."
            cp -R "Frameworks/OpenSSL.framework" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/"
            rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/OpenSSL.framework/Headers"
        fi
        if [[ -d "Frameworks/IDevice.framework" ]]; then
            echo "📥 嵌入 IDevice.framework (纯 C/Rust 通信核心，iOS 17 兼容必备)..."
            cp -R "Frameworks/IDevice.framework" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/"
            rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/IDevice.framework/Headers"
            rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/IDevice.framework/Modules"
        fi
        if [[ -d "Frameworks/LiveContainerShared.framework" ]]; then
            echo "📥 嵌入 LiveContainerShared.framework..."
            cp -R "Frameworks/LiveContainerShared.framework" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/"
        fi
        if [[ -d "Frameworks/CydiaSubstrate.framework" ]]; then
            echo "📥 嵌入 CydiaSubstrate.framework..."
            cp -R "Frameworks/CydiaSubstrate.framework" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/"
        fi
        # 官方 LiveContainerSwiftUI 源码由 LCContainerModule target 直接编译，这里补全构建产物；
        # 同时兜底清理旧构建产物中可能残留的预编译 LiveContainerSwiftUI / SideInstallerFFI。
        echo "📥 嵌入 Gnoix LiveContainer 容器模块依赖..."
        mkdir -p "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks"
        if [[ -d "${BUILT_PRODUCTS_DIR}/LCContainerModule.framework" ]]; then
            echo "📥 补全 LCContainerModule.framework (官方 LC 容器内核/模型内置模块)..."
            rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/LCContainerModule.framework"
            cp -R "${BUILT_PRODUCTS_DIR}/LCContainerModule.framework" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/"
        fi
        rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/LiveContainerSwiftUI.framework"
        rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/SideInstallerFFI.framework"
        for dylib in Frameworks/*.dylib; do
            if [[ -f "$dylib" ]]; then
                echo "📥 嵌入 $(basename "$dylib")..."
                cp "$dylib" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/"
            fi
        done

        # 100% 使用官方 LiveContainer Frameworks/TweakLoader.dylib 与 CydiaSubstrate.framework
        if [[ -d "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/LiveProcess.appex" ]]; then
            mkdir -p "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/LiveProcess.appex/Frameworks"
            if [[ -f "Frameworks/TweakLoader.dylib" ]]; then
                cp -f "Frameworks/TweakLoader.dylib" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/LiveProcess.appex/Frameworks/TweakLoader.dylib"
            fi
            if [[ -d "Frameworks/CydiaSubstrate.framework" ]]; then
                cp -R "Frameworks/CydiaSubstrate.framework" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/LiveProcess.appex/Frameworks/"
            fi
        fi

        if [[ -f "Gnoix/AutoSign/DummyExecutable" ]]; then
            echo "📥 嵌入 DummyExecutable..."
            cp "Gnoix/AutoSign/DummyExecutable" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/"
        fi
        if [[ -d "Gnoix/AutoSign/Certificates" ]]; then
            echo "📥 嵌入本地直装根证书与服务凭证..."
            mkdir -p "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Certificates"
            cp -R Gnoix/AutoSign/Certificates/* "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Certificates/"
            if [[ -f "Gnoix/AutoSign/Certificates/server.p12" ]]; then
                cp Gnoix/AutoSign/Certificates/server.p12 "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/"
            fi
            if [[ -f "Gnoix/AutoSign/Certificates/backloop.p12" ]]; then
                cp Gnoix/AutoSign/Certificates/backloop.p12 "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/"
            fi
            cp Gnoix/AutoSign/Certificates/GnoixRootCA.mobileconfig "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/"
        fi
        # 清理 GnoixHostUI.framework 中重复打包的裸 PNG 图标（主包 Assets.car 与 icon-1024.png 已包含），立省 ~1.5MB
        rm -f "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/GnoixHostUI.framework"/icon-*.png 2>/dev/null || true

        # ✂️ 剥离所有嵌入动态库与主框架的本地调试符号（保留动态导出表），显著缩减包体 (~20MB+) 且不影响任何运行时反射/符号解析
        echo "✂️ 正在剥离动态库调试符号 (strip -x)..."
        for fw_dir in "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks"/*.framework; do
            [[ -d "$fw_dir" ]] || continue
            fw_bin="$fw_dir/$(basename "$fw_dir" .framework)"
            if [[ -f "$fw_bin" ]]; then
                strip -x "$fw_bin" 2>/dev/null || true
            fi
        done
        
        # 清理可能存在的旧签名与描述文件，确保输出 100% 纯净的原生无内置证书 IPA (便于各类 ID 签工具重新注入)
        rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/_CodeSignature"
        rm -f "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/embedded.mobileprovision"
        # 核心修复：纯净空壳拆分后 AutoRenewAppsIntent 位于 GnoixHostUI.framework，
        # 必须用 GnoixHostUI.framework/Metadata.appintents 覆盖顶层陈旧的 Metadata.appintents（旧文件仍指向不存在的 Gnoix.AutoRenewAppsIntent），
        # 确保系统「快捷指令」App 能正确识别并后台执行 GnoixHostUI.AutoRenewAppsIntent！
        if [[ -d "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/GnoixHostUI.framework/Metadata.appintents" ]]; then
            echo "⚡ 同步 GnoixHostUI.framework 最新 AppIntents 元数据至主包根目录..."
            rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Metadata.appintents"
            cp -R "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/GnoixHostUI.framework/Metadata.appintents" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Metadata.appintents"
        fi
        # 修正 Xcode 自动生成的 App Intents 元数据中的 Bundle ID，保留快捷指令核心架构并适配发布标识 (确保系统「快捷指令」App 列表中正常识别 Gnoix)
        for ssu_file in \
            "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Metadata.appintents/root.ssu.yaml" \
            "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks/GnoixHostUI.framework/Metadata.appintents/root.ssu.yaml"; do
            if [[ -f "$ssu_file" ]]; then
                sed -i '' "s/bundleIdentifier: .*/bundleIdentifier: ${TARGET_BUNDLE_ID}/g" "$ssu_file" 2>/dev/null || true
            fi
        done
        find "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks" -type d -name "_CodeSignature" -exec rm -rf {} + 2>/dev/null || true
        if [[ -d "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns" ]]; then
            find "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns" -type d -name "_CodeSignature" -exec rm -rf {} + 2>/dev/null || true
            find "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns" -type f -name "embedded.mobileprovision" -delete 2>/dev/null || true
            for ext in "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns"/*.appex; do
                if [[ -d "$ext" && -f "$ext/Info.plist" ]]; then
                    ext_name=$(basename "$ext" .appex)
                    ext_exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$ext/Info.plist" 2>/dev/null || echo "$ext_name")
                    if [[ -f "$ext/$ext_exe" ]]; then
                        chmod +x "$ext/$ext_exe" 2>/dev/null || true
                    fi
                    HOST_ACTUAL_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || echo "cn.oily.gnoix")
                    ext_suffix=$(echo "$ext_name" | tr '[:upper:]' '[:lower:]')
                    if [[ "$ext_suffix" == "liveprocess" ]]; then
                        ext_suffix="gnoixprocess"
                    elif [[ "$ext_suffix" == "gnoixshareextension" ]]; then
                        ext_suffix="share"
                    elif [[ "$ext_suffix" == "gnoixloopbacktunnel" ]]; then
                        ext_suffix="loopback"
                    elif [[ "$ext_suffix" == "gnoixproxytunnel" ]]; then
                        ext_suffix="proxy"
                    elif [[ "$ext_suffix" == "gnoixwidget" ]]; then
                        ext_suffix="widget"
                    fi
                    EXPECTED_EXT_ID="${HOST_ACTUAL_ID}.${ext_suffix}"
                    CUR_EXT_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$ext/Info.plist" 2>/dev/null || echo "")
                    if [[ "$CUR_EXT_ID" != "$EXPECTED_EXT_ID" ]]; then
                        echo "🔧 对齐插件 Bundle ID: $CUR_EXT_ID -> $EXPECTED_EXT_ID"
                        /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $EXPECTED_EXT_ID" "$ext/Info.plist" 2>/dev/null || true
                    fi
                    if [[ -n "${TARGET_APP_VER:-}" ]]; then
                        /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TARGET_APP_VER" "$ext/Info.plist" 2>/dev/null || true
                    fi
                    if [[ -n "${TARGET_APP_BUILD:-}" ]]; then
                        /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $TARGET_APP_BUILD" "$ext/Info.plist" 2>/dev/null || true
                    fi
                    echo "🧩 已打包 Gnoix Process: PlugIns/${ext_name}.appex"
                fi
            done
        fi

        # 将可选 VPN 扩展从主 App 的 PlugIns 中剥离，避免主 IPA 无谓增大 ~10MB；
        # 若主工程未内嵌 GnoixProxyTunnel.appex（便于 Xcode 免费账号直跑），则在此独立编译打包为 GnoixVPNExtension.zip
        if [[ -d "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/GnoixProxyTunnel.appex" ]]; then
            echo "🧩 剥离按需下载的 VPN 扩展组件 GnoixProxyTunnel.appex..."
            cp -R "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/GnoixProxyTunnel.appex" "$VPN_EXT_STAGE/"
            rm -rf "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns/GnoixProxyTunnel.appex"
        else
            echo "🧩 独立编译可选 VPN 扩展组件 GnoixProxyTunnel.appex..."
            if xcodebuild build \
                -project Gnoix.xcodeproj \
                -target GnoixProxyTunnel \
                -configuration "$BUILD_CONFIGURATION" \
                -destination "$DESTINATION" \
                -derivedDataPath "$DERIVED_DATA_PATH" \
                CODE_SIGNING_ALLOWED=NO \
                CODE_SIGNING_REQUIRED=NO \
                CODE_SIGN_IDENTITY="" >/tmp/gnoix_proxy_build.log 2>&1; then
                if [[ -d "${BUILT_PRODUCTS_DIR}/GnoixProxyTunnel.appex" ]]; then
                    cp -R "${BUILT_PRODUCTS_DIR}/GnoixProxyTunnel.appex" "$VPN_EXT_STAGE/"
                    rm -rf "$VPN_EXT_STAGE/GnoixProxyTunnel.appex/_CodeSignature"
                    rm -f "$VPN_EXT_STAGE/GnoixProxyTunnel.appex/embedded.mobileprovision"
                    HOST_ACTUAL_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null || echo "${TARGET_BUNDLE_ID}")
                    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${HOST_ACTUAL_ID}.proxy" "$VPN_EXT_STAGE/GnoixProxyTunnel.appex/Info.plist" 2>/dev/null || true
                    if [[ -n "${TARGET_APP_VER:-}" ]]; then
                        /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TARGET_APP_VER" "$VPN_EXT_STAGE/GnoixProxyTunnel.appex/Info.plist" 2>/dev/null || true
                    fi
                    if [[ -n "${TARGET_APP_BUILD:-}" ]]; then
                        /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $TARGET_APP_BUILD" "$VPN_EXT_STAGE/GnoixProxyTunnel.appex/Info.plist" 2>/dev/null || true
                    fi
                fi
            else
                echo "⚠️ GnoixProxyTunnel.appex 独立编译失败，跳过生成 GnoixVPNExtension.zip（详见 /tmp/gnoix_proxy_build.log）"
            fi
        fi

        # 严格校验并修复 Frameworks 目录下各动态库的 CFBundleIdentifier，确保独一无二，绝不与主 App 冲突 (防止 iOS installd 报 DuplicateIdentifier)
        for fw in "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks"/*.framework; do
            if [[ -d "$fw" && -f "$fw/Info.plist" ]]; then
                fw_name=$(basename "$fw" .framework)
                fw_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$fw/Info.plist" 2>/dev/null || echo "")
                if [[ "$fw_id" == "$TARGET_BUNDLE_ID" || "$fw_id" == *".Gnoix" || -z "$fw_id" ]]; then
                    new_fw_id="org.cocoapods.${fw_name}"
                    echo "🔧 修正 Framework Bundle ID: $fw_name ($fw_id -> $new_fw_id)"
                    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $new_fw_id" "$fw/Info.plist" 2>/dev/null || \
                    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $new_fw_id" "$fw/Info.plist" 2>/dev/null || true
                fi
            fi
        done

        # App Group 只在「打包签名」阶段注入：
        # 打包阶段仅注入免费个人 Apple ID 也支持的 increased-memory-limit 权限。
        # 不再默认硬塞 com.apple.security.application-groups 与 extended-virtual-addressing：
        # 1) 避免老账号曾注册过大写 group.cn.oily.Gnoix.<TeamID> 导致 iloader/isideload 报 Developer Error 35；
        # 2) 避免部分免费账号不支持新建 App Group / extended-virtual-addressing 导致第三方签名器安装失败。
        # 如需系统级 App Group，可在 Gnoix 端内自签设置中按需开启「App Group 自动注入」。
        PKG_ENT_DIR="$(mktemp -d)"
        HOST_SIGN_ENT="$PKG_ENT_DIR/host.entitlements"
        EXT_SIGN_ENT="$PKG_ENT_DIR/ext.entitlements"
        cp "Gnoix/Gnoix.entitlements" "$HOST_SIGN_ENT"
        cp "LiveProcess/LiveProcess.entitlements" "$EXT_SIGN_ENT"
        for ent in "$HOST_SIGN_ENT" "$EXT_SIGN_ENT"; do
            sed -i '' 's/\$(AppIdentifierPrefix)/0000000000./g' "$ent"
            /usr/libexec/PlistBuddy -c "Delete :com.apple.security.application-groups" "$ent" >/dev/null 2>&1 || true
            /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.kernel.extended-virtual-addressing" "$ent" >/dev/null 2>&1 || true
            /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.kernel.increased-memory-limit" "$ent" >/dev/null 2>&1 || true
            /usr/libexec/PlistBuddy -c "Add :com.apple.developer.kernel.increased-memory-limit bool true" "$ent" >/dev/null 2>&1 || true
        done
        echo "🧩 已在签名用 entitlements 中注入内存扩展权限（已跳过 App Group 以 100% 兼容 iloader / AltStore / SideStore）"

        # 全组件 Ad-Hoc 递归深度签名 (从内到外逐一签名，生成合法 Mach-O CodeDirectory 与哈希，完美兼容 iOS 16.5 巨魔及自签)
        # 严格 fail-fast：任意组件签名失败直接中止打包并非零退出，禁止静默降级或吞掉错误。
        ad_hoc_sign() {
            local target="$1"
            local ent_file="${2:-}"
            if [[ -n "$ent_file" ]]; then
                if ! codesign --force -s - --entitlements "$ent_file" "$target"; then
                    echo "❌ 签名失败（含 entitlements: $ent_file）: $target" >&2
                    exit 1
                fi
            else
                if ! codesign --force -s - "$target"; then
                    echo "❌ 签名失败: $target" >&2
                    exit 1
                fi
            fi
        }

        echo "🔏 执行全组件 Ad-Hoc 递归深度签名 (兼容 iOS 16.5 巨魔与各类自签)..."
        sign_count=0

        # 1. 签名所有独立动态库及辅助二进制
        for dylib in "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks"/*.dylib; do
            if [[ -f "$dylib" ]]; then
                ad_hoc_sign "$dylib"
                sign_count=$((sign_count + 1))
                echo "  ✓ [dylib] $(basename "$dylib")"
            fi
        done
        if [[ -f "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/DummyExecutable" ]]; then
            ad_hoc_sign "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/DummyExecutable"
            sign_count=$((sign_count + 1))
            echo "  ✓ [bin] DummyExecutable"
        fi

        # 2. 签名所有 Frameworks
        for fw in "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/Frameworks"/*.framework; do
            if [[ -d "$fw" ]]; then
                ad_hoc_sign "$fw"
                sign_count=$((sign_count + 1))
                echo "  ✓ [framework] $(basename "$fw")"
            fi
        done

        # 3. 签名所有 App Extension (PlugIns) 及其内嵌 Frameworks/dylib
        if [[ -d "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns" ]]; then
            for ext in "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}/PlugIns"/*.appex; do
                if [[ -d "$ext" ]]; then
                    if [[ -d "$ext/Frameworks" ]]; then
                        for ext_dylib in "$ext/Frameworks"/*.dylib; do
                            if [[ -f "$ext_dylib" ]]; then
                                ad_hoc_sign "$ext_dylib"
                                sign_count=$((sign_count + 1))
                                echo "  ✓ [appex-dylib] $(basename "$ext")/$(basename "$ext_dylib")"
                            fi
                        done
                        for ext_fw in "$ext/Frameworks"/*.framework; do
                            if [[ -d "$ext_fw" ]]; then
                                ad_hoc_sign "$ext_fw"
                                sign_count=$((sign_count + 1))
                                echo "  ✓ [appex-framework] $(basename "$ext")/$(basename "$ext_fw")"
                            fi
                        done
                    fi
                    ext_base=$(basename "$ext" .appex)
                    ext_ent_src=""
                    if [[ "$ext_base" == "GnoixShareExtension" && -f "GnoixShareExtension/GnoixShareExtension.entitlements" ]]; then
                        ext_ent_src="GnoixShareExtension/GnoixShareExtension.entitlements"
                    elif [[ "$ext_base" == "GnoixLoopbackTunnel" && -f "GnoixLoopbackTunnel/GnoixLoopbackTunnel.entitlements" ]]; then
                        ext_ent_src="GnoixLoopbackTunnel/GnoixLoopbackTunnel.entitlements"
                    elif [[ "$ext_base" == "GnoixProxyTunnel" && -f "GnoixProxyTunnel/GnoixProxyTunnel.entitlements" ]]; then
                        ext_ent_src="GnoixProxyTunnel/GnoixProxyTunnel.entitlements"
                    elif [[ "$ext_base" == "GnoixWidget" && -f "GnoixWidget/GnoixWidget.entitlements" ]]; then
                        ext_ent_src="GnoixWidget/GnoixWidget.entitlements"
                    fi
                    if [[ -n "$ext_ent_src" ]]; then
                        ext_ent_tmp="$PKG_ENT_DIR/${ext_base}.entitlements"
                        cp "$ext_ent_src" "$ext_ent_tmp"
                        sed -i '' 's/\$(AppIdentifierPrefix)/0000000000./g' "$ext_ent_tmp"
                        ad_hoc_sign "$ext" "$ext_ent_tmp"
                    elif [[ -f "$EXT_SIGN_ENT" ]]; then
                        ad_hoc_sign "$ext" "$EXT_SIGN_ENT"
                    else
                        ad_hoc_sign "$ext"
                    fi
                    sign_count=$((sign_count + 1))
                    echo "  ✓ [appex] $(basename "$ext")"
                fi
            done
        fi

        # 3.5 单独签名待打包的 VPN 扩展组件（用户内嵌时会移除旧签名并用其 P12 重签）
        if [[ -d "$VPN_EXT_STAGE/GnoixProxyTunnel.appex" ]]; then
            if [[ -f "GnoixProxyTunnel/GnoixProxyTunnel.entitlements" ]]; then
                vpn_ext_ent_tmp="$PKG_ENT_DIR/GnoixProxyTunnel_stage.entitlements"
                cp "GnoixProxyTunnel/GnoixProxyTunnel.entitlements" "$vpn_ext_ent_tmp"
                sed -i '' 's/\$(AppIdentifierPrefix)/0000000000./g' "$vpn_ext_ent_tmp"
                ad_hoc_sign "$VPN_EXT_STAGE/GnoixProxyTunnel.appex" "$vpn_ext_ent_tmp"
            else
                ad_hoc_sign "$VPN_EXT_STAGE/GnoixProxyTunnel.appex"
            fi
            sign_count=$((sign_count + 1))
            echo "  ✓ [appex-optional] GnoixProxyTunnel.appex"
        fi

        # 4. 签名主 App
        if [[ -f "$HOST_SIGN_ENT" ]]; then
            ad_hoc_sign "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}" "$HOST_SIGN_ENT"
        else
            ad_hoc_sign "$OUTPUT_DIR/Payload/${FULL_PRODUCT_NAME}"
        fi
        sign_count=$((sign_count + 1))
        echo "  ✓ [app] ${FULL_PRODUCT_NAME}"
        echo "✅ 全组件 Ad-Hoc 深度签名完成 (共签名 ${sign_count} 个组件)"
        rm -rf "$PKG_ENT_DIR"

        cd "$OUTPUT_DIR"
        zip -q -9 -ry "../Gnoix.ipa" Payload
        cd ..
        rm -rf "$OUTPUT_DIR"

        # 生成可供 App 内按需下载的 VPN 扩展组件包（GnoixVPNExtension.zip）
        if [[ -d "$VPN_EXT_STAGE/GnoixProxyTunnel.appex" ]]; then
            mkdir -p dist/plugins
            VPN_EXT_ZIP_ABS="$(pwd)/dist/plugins/GnoixVPNExtension.zip"
            rm -f "$VPN_EXT_ZIP_ABS"
            (cd "$VPN_EXT_STAGE" && zip -q -9 -ry "$VPN_EXT_ZIP_ABS" GnoixProxyTunnel.appex)
            echo "🧩 已生成可选 VPN 扩展组件: dist/plugins/GnoixVPNExtension.zip ($(du -h "$VPN_EXT_ZIP_ABS" | cut -f1))"
        fi

        # 🛡️ 安全熔断检测：断言校验最终生成的 IPA 中绝对不能出现任何个人 Team ID 后缀
        CHECK_LEAK=$(unzip -p "$IPA_PATH" "Payload/${FULL_PRODUCT_NAME}/Info.plist" 2>/dev/null | plutil -p - 2>/dev/null | grep -E "cn\.oily\.[a-zA-Z0-9]+\.[a-zA-Z0-9]{10}" || true)
        if [[ -n "$CHECK_LEAK" ]]; then
            echo "❌ [安全拦截] 发布包主 Info.plist 检测到包含个人 Team ID: $CHECK_LEAK"
            rm -f "$IPA_PATH"
            exit 1
        fi
        
        # 检查是否要求使用独立证书预签名 (默认为无内置证书纯净包，专供 Apple ID 签 / Sideloadly / AltStore / SideStore)
        SHOULD_SIGN="${SIGN_WITH_CERT:-false}"
        if [[ "${2:-}" == "--sign" || "${SIGN_IPA:-}" == "1" || "${SIGN_IPA:-}" == "true" ]]; then
            SHOULD_SIGN="true"
        fi

        if [[ "$SHOULD_SIGN" == "true" ]]; then
            ZSIGN_BIN=$(which zsign 2>/dev/null || echo "/opt/homebrew/bin/zsign")
            if [[ ! -x "$ZSIGN_BIN" && -x "/tmp/zsign_test/bin/zsign" ]]; then
                ZSIGN_BIN="/tmp/zsign_test/bin/zsign"
            fi

            P12_PATH="Gnoix/AutoSign/DefaultCustomCert.p12"
            MP_PATH="Gnoix/AutoSign/DefaultCustom.mobileprovision"
            if [[ ! -f "$P12_PATH" || ! -f "$MP_PATH" ]]; then
                P12_PATH=$(ls /Users/oily/Downloads/证书*/*.p12 2>/dev/null | head -n 1 || true)
                MP_PATH=$(ls /Users/oily/Downloads/证书*/*.mobileprovision 2>/dev/null | head -n 1 || true)
            fi

            if [[ -f "$P12_PATH" && -f "$MP_PATH" && -x "$ZSIGN_BIN" ]]; then
                echo "🔏 正在使用 1 年独立证书预签名 (最高压缩率 -z 9)..."
                "$ZSIGN_BIN" -k "$P12_PATH" -p 1 -m "$MP_PATH" -z 9 -S -o "./Gnoix_signed.ipa" "./Gnoix.ipa"
                mv -f "./Gnoix_signed.ipa" "./Gnoix.ipa"
                echo "✅ 签名完成: $(pwd)/Gnoix.ipa"
            else
                echo "⚠️ 未找到 zsign 或签名证书，输出原始未签名 IPA"
            fi
        else
            echo "📦 已输出纯净未签名 IPA 包 (无任何内置/预签名证书，完美适配 Apple ID 签名安装)"
        fi
        
        echo "🎉 IPA打包完成: $(pwd)/Gnoix.ipa (大小: $(du -h ./Gnoix.ipa | cut -f1))"
        ;;
    "run")
        echo "🚀 运行项目(模拟器)..."
        DEST_SIM="platform=iOS Simulator,name=${RUN_DEVICE_NAME}"
        xcodebuild build -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -configuration "Debug" -destination "$DEST_SIM"
        
        sim_settings="$(xcodebuild -showBuildSettings -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -configuration "Debug" -destination "$DEST_SIM" 2>/dev/null)"
        SIM_APP_PATH="$(echo "$sim_settings" | awk -F' = ' '/BUILT_PRODUCTS_DIR = / {print $2; exit}')/$(echo "$sim_settings" | awk -F' = ' '/FULL_PRODUCT_NAME = / {print $2; exit}')"
        SIM_BUNDLE_ID="$(echo "$sim_settings" | awk -F' = ' '/PRODUCT_BUNDLE_IDENTIFIER = / {print $2; exit}')"

        xcrun simctl boot "$RUN_DEVICE_NAME" 2>/dev/null || true
        xcrun simctl bootstatus "$RUN_DEVICE_NAME" -b
        xcrun simctl install "$RUN_DEVICE_NAME" "$SIM_APP_PATH"
        xcrun simctl launch "$RUN_DEVICE_NAME" "$SIM_BUNDLE_ID"
        echo "✅ 应用已在模拟器启动"
        ;;
    "test")
        echo "🧪 运行测试..."
        xcodebuild test -workspace "$WORKSPACE_PATH" -scheme "$SCHEME_NAME" -configuration "$BUILD_CONFIGURATION" -destination "$DESTINATION"
        echo "✅ 测试完成"
        ;;
    *)
        echo "使用方法: $0 [clean|build|ipa|run|test]"
        echo ""
        echo "命令说明:"
        echo "  ipa    - 构建并打包生成 SideStore/AltStore 安装用的 IPA 文件"
        echo "  build  - 构建项目"
        echo "  clean  - 清理项目构建文件"
        echo "  run    - 构建并在模拟器中运行项目"
        echo "  test   - 运行项目测试"
        echo ""
        echo "示例:"
        echo "  $0 ipa    # 生成可安装的 .ipa 文件"
        echo "  $0 build  # 仅构建"
        ;;
esac 
