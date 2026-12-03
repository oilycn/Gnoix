# QUICKSTART（开源宿主版）

这份文档只保留最短路径：从源码构建并运行 **Gnoix 纯净宿主**。

> 业务插件（视频 / 小说 / 音乐 / 定位）不在本仓库内，它们以独立 `.gnoixplugin` 形式分发。

## 0. 环境准备

- macOS 14+
- Xcode 16+
- iOS 16+ 真机（必需：`Frameworks/LiveContainerShared.framework` 等预编译二进制只提供 arm64 设备切片，模拟器无法链接）
- CocoaPods

## 1. 拉取并安装依赖

```bash
git clone https://github.com/oilycn/Gnoix.git
cd Gnoix
pod install
open Gnoix.xcworkspace
```

## 2. 配置本地签名

```bash
cp Config.example.xcconfig Config.local.xcconfig
```

然后编辑 `Config.local.xcconfig`：

```xcconfig
DEVELOPMENT_TEAM = 你的 Team ID
GNOIX_BUNDLE_ID_PREFIX = com.yourname.gnoix
```

也可以不创建 `Config.local.xcconfig`，直接在 Xcode 的 **Signing & Capabilities** 中填写 Team 与 Bundle Identifier。

> 免费个人 Apple ID 请把 `Gnoix` Target 的 `CODE_SIGN_ENTITLEMENTS` 切换为 `Gnoix/Gnoix.Contributor.entitlements`；完整版 entitlements 需要付费账号或侧载工具重写。

## 3. 在 Xcode 运行

1. 选择 Scheme：`Gnoix`
2. 连接一台 iOS 16+ 真机
3. 按 `Cmd + R`

> 选择模拟器会在链接 `LiveProcess` 时失败，这是设备专属二进制导致的，不是代码问题。

## 4. 仅验证编译（无需证书）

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

## 5. 命令行构建

```bash
./build.sh build
./build.sh test
```

如果本机模拟器型号与脚本默认值不一致，请在 `build.sh` 里改 `DESTINATION`。

## 6. 常见问题

### 编译失败
- 先确认是用 `.xcworkspace` 打开的项目
- 执行 `pod install` 后再编译
- 确认不是选到了模拟器

### 插件没有加载
- 确认插件 `manifest.json` 的 `apiVersion` 与宿主 `ModulePluginLoader.apiVersion` 一致
- 确认插件已放入 `Documents/Plugins` 或在「设置 → 插件管理」中导入

---

构建与依赖的约定见 [`docs/BUILD.md`](docs/BUILD.md)，预编译二进制来源见 [`DEPENDENCIES.md`](DEPENDENCIES.md)。
