# Gnoix

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](./LICENSE)
[![Platform: iOS 16+](https://img.shields.io/badge/iOS-16.0%2B-lightgrey.svg)](https://developer.apple.com/ios/)

官方网址：https://gnoix.com

**Gnoix** 是一款面向 iOS 16+ 的纯净模块化宿主与端内自签/沙盒多任务容器平台：

- **端内自动签名与续签引擎**（`Gnoix/AutoSign/`）：支持远程 Anisette V3、GrandSlam 长效票据无密码静默刷新、免 VPN 本机直连（Wi-Fi / 个人热点 + [修复版 GnoixPair](https://github.com/Movesxml/GnoixPair) 配对文件）及本地回环通道（RemotePairing / RSD）自动回退、云端证书交互管理与原生自签「休眠 / 恢复」槽位切换。
- **沙盒容器与多任务浮窗引擎**（`Gnoix/Container/`、`LiveProcess/`）：基于 LiveContainer 核心提供免 JIT 沙盒运行、单开/多任务窗口切换、端内 JIT/TXM 调试挂载与桌面快捷图标。
- **ABI 稳定插件宿主与 SDK**（`PluginKit/`、`Gnoix/PluginHost/`）：通过启用 Swift Library Evolution 的 `GnoixPluginKit` 动态加载外部 `.gnoixplugin` 模块，宿主本身不包含任何具体业务插件代码。

---

## 从源码构建（Build from Source）

> 详细构建约定见 [`docs/BUILD.md`](./docs/BUILD.md) 与 [`QUICKSTART.md`](./QUICKSTART.md)；依赖与预编译二进制对应源码见 [`DEPENDENCIES.md`](./DEPENDENCIES.md)。

### 1. 环境要求
- macOS + Xcode 16+
- CocoaPods（`brew install cocoapods`）
- **仅支持真机 / `generic/platform=iOS` 构建**（预编译框架仅含 arm64 真机切片，不支持模拟器）

### 2. 安装依赖
```bash
pod install
open Gnoix.xcworkspace
```

### 3. 本地签名与贡献者配置
1. 复制签名配置模板：
   ```bash
   cp Config.example.xcconfig Config.local.xcconfig
   ```
   `Config.xcconfig` 会自动 `#include?` 这个本地文件，因此你可以在 `Config.local.xcconfig` 中配置 `DEVELOPMENT_TEAM` 与 `GNOIX_BUNDLE_ID_PREFIX`，无需重新 `pod install`；也可以继续在 Xcode 的 **Signing & Capabilities** 中手动填写。
2. **免费个人 Apple ID 贡献者注意**：
   - 完整发布版 `Gnoix.entitlements` 包含内存扩展权限（`increased-memory-limit`）与多组 Keychain Access Groups，部分能力需要付费开发者账号或由侧载工具自动重写。
   - 若使用免费 Apple ID 直接在 Xcode 真机调试，请将 `Gnoix` Target 的 `CODE_SIGN_ENTITLEMENTS` 切换为仓库自带的精简模板：
     `Gnoix/Gnoix.Contributor.entitlements`
3. 仅验证编译（无需任何证书）：
   ```bash
   xcodebuild \
     -workspace Gnoix.xcworkspace \
     -scheme Gnoix \
     -configuration Debug \
     -sdk iphoneos \
     -destination 'generic/platform=iOS' \
     CODE_SIGNING_ALLOWED=NO \
     DEVELOPMENT_TEAM="" \
     build
   ```

### 4. GitHub Actions 一键打包与发布（Windows 无 Xcode 时使用）

- 推送到 `main` 会自动执行 Debug 构建、Release 打包、IPA 校验，并创建 GitHub Release（标签格式 `v<版本>-build<构建号>`，同时上传 `.ipa` 与 `.sha256`）。
- 也可以在 Actions 页面手动运行 **Build, Package & Publish Gnoix (iOS)**：勾选 `skip_audit` 可跳过历史 gitleaks 误报，勾选 `publish_release` 会自动发布 Release；只验证时将 `publish_release` 留空/关闭即可。
- CI 使用 `build.sh ipa` 生成项目发布约定的 **Ad-Hoc 签名、无描述文件、供后续自签**的 IPA，不包含任何 Apple 证书或描述文件，也不上传签名密钥。

---

## 插件开发（`PluginKit`）

第三方开发者可基于 [`PluginKit/`](./PluginKit/) 中的 `GnoixPluginEntryPoint` 与 `GnoixPluginManifest` 协议构建独立的 `.gnoixplugin` 扩展模块，无需修改宿主源码。

`PluginKit` / `GnoixPluginKit` SDK 以 **MIT** 协议提供（见 [`PluginKit/LICENSE`](./PluginKit/LICENSE)），方便第三方插件开发者自由使用；宿主本体仍为 AGPL-3.0。

---

## 相关文档

- [`QUICKSTART.md`](./QUICKSTART.md) — 快速上手与本地调试
- [`docs/BUILD.md`](./docs/BUILD.md) — 完整构建说明与工程约定
- [`DEPENDENCIES.md`](./DEPENDENCIES.md) — 依赖与预编译二进制对应源码清单
- [`SECURITY.md`](./SECURITY.md) — 漏洞报告渠道、密钥与凭据处理约定
- [`Anisette服务简便搭建.md`](./Anisette服务简便搭建.md) — 自建 Anisette V3 服务指南
- [`Gnoix视频源开发指南与技术说明文档.md`](./Gnoix视频源开发指南与技术说明文档.md) — 视频源与扩展开发说明

---

## 开源协议（License）

- 本仓库（Gnoix 纯净宿主）采用 **GNU Affero General Public License v3.0 (AGPL-3.0)** 协议开源，详见 [`LICENSE`](./LICENSE)。
- `PluginKit` / `GnoixPluginKit` 插件 SDK 采用 **MIT** 协议，详见 [`PluginKit/LICENSE`](./PluginKit/LICENSE)。
- 第三方开源组件清单及完整协议文本见 [`THIRD_PARTY_LICENSES.md`](./THIRD_PARTY_LICENSES.md) 与 [`Licenses/`](./Licenses/)。
