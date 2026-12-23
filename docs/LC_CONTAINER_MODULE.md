# Gnoix 内置官方 LiveContainer 容器模块（方案 A）

## 目标与结构

- 容器 Tab 使用 Gnoix 既有容器页（`AutoSignView`：顶部按钮、应用商店/VPN、搜索、证书续签、分类、自签/沙盒统一列表、容器设置中心均保持原样）。
- `LCContainerModule` 作为 Gnoix 内置底层容器模块编译，源码直接来自 `Vendor/LiveContainer/LiveContainerSwiftUI`（不拷贝、不手工维护分叉）：
  - `LCContainerModuleBridge.swift`：对 Gnoix 暴露桥接协议与运行时入口。
  - `LCContainerModuleHooks.swift`：用 Objective-C Runtime 接管官方 LC 的证书读取、签名与启动入口，统一转交 Gnoix。
- 统一服务层 `Gnoix/Container/GnoixContainerService.swift`：
  - 容器页、快捷方式、URL/分享、多任务、MCP 与 LC 钩子的启动 / 安装 / 删除 / 重签 / 扫描 / JIT / 修复操作统一从服务层进入；
  - 证书读取（`LCCertificateData` / Keychain 密码）与 LC 官方签名入口（`LCUtils.signAppBundleWithZSign` / `signFilesWithZSignWithURLs`）统一回退到 Gnoix `ZSignBridge`。
- 宿主适配 `Gnoix/Container/LCContainerHostAdapter.swift` 只把 LC 模块回调转交 `GnoixContainerService`：
  - 单开 / 多任务启动统一回到 `GnoixContainerService.launchAppFromLCModule`，保留 Gnoix 现有签名、插件、JIT 与多任务链路。
- 官方 LC 模型 catalog `LCContainerModule/LCContainerCatalog.swift` 使用 `LCAppInfo` 提供 `readAppInfo` / `writeAppInfo` / `updateAppInfo` 元数据入口与 `installedAppCount` 解析校验；`GnoixContainerService.scanInstalledApps` 会在 Gnoix 扫描后用官方 LC 模型回读校验，记录两边数量不一致告警。
- 宿主侧 `LCAppInfo.plist` 写入已统一收口：容器扫描、JIT 偏好、兼容设置、安装/覆盖/克隆、启动前字段同步、待签名标记清理、公共插件同步、多数据容器、桌面快捷方式、迁移恢复重连及多任务启动前历史兼容，均经 `GnoixContainerService` -> 官方 `LCAppInfo.info()/save()` 读写，不再由各业务文件自行拼装 plist 写盘。
- 多任务 Objective-C 控制器的历史兼容字段通过 C 桥接 `GnoixNormalizeLegacyMultiTaskLCAppInfo` 调用同一服务层。
- 已删除 Gnoix 侧复制的 `LiveContainerSwiftUIApp.init` 数据加载镜像，避免两套扫描逻辑重复写 `LCAppInfo.plist`。
- 唯一保留的原始 plist 写入位于 `Gnoix/App/main.m` 客态启动早期：此时 `GnoixHostUI` / `LCContainerModule` 尚未加载，仅作为无 SceneManifest 老应用等场景的启动前兜底；宿主正常路径已提前写好对应字段。
- 默认不再直接展示官方 LC 原始 `LCAppListView` / LC 设置页，避免出现 LC 自带设置、证书、自签与 Gnoix 两套割裂界面；LC 证书、启动、插件与客态运行时全部经 Gnoix 桥接层接入。

## 同步官方源码

```bash
./scripts/sync_lc_core.sh          # 拉取 LC_CORE_VERSION.txt 固定 commit，并合并本地化
./scripts/sync_lc_core.sh --latest # 拉取官方最新提交（谨慎）
./build.sh build                   # 真机 Release 构建
```

- `Vendor/LiveContainer/` 不纳入 Git（见 `.gitignore`），首次克隆后必须先运行 `scripts/sync_lc_core.sh`。
- 容器 UI 不再以预编译 `LiveContainerSwiftUI.framework` 形式嵌入；`scripts/sync_lc_core.sh` 只同步 `LiveContainerShared.framework`、`CydiaSubstrate.framework` 与官方 dylib，`LCContainerModule` target 直接编译 `Vendor/LiveContainer/LiveContainerSwiftUI` 源码。Gnoix 侧已移除旧预编译框架的动态加载与相关残留调用。
- 官方本地化文案由 `scripts/merge_lc_localization.py` 增量合并到 `Gnoix/Resources/Localizable.xcstrings`（只补充缺失 key/语言，不覆盖 Gnoix 已有文案），同步脚本会自动执行。
- 若上游 `LiveContainerSwiftUI` 新增文件，fileSystemSynchronizedGroup 会自动纳入新文件；Gnoix 侧只维护桥接与 catalog 适配文件。

## 与官方 LiveContainer 行为对齐

- `LCContainerInfo.plist` 按官方结构维护 `appIdentifier`、`name`、`keychainGroupId`、`isolateAppGroup`、`spoofIdentifierForVendor`；新建数据容器随机分配空闲的隔离 Keychain 组（0...127），旧容器缺少该字段时保留组 0 避免已有登录态丢失。
- 上游 LiveContainer 与 Gnoix 当前均以 Xcode 27.2 / iOS 27 SDK 构建；官方 LC 在新装应用时默认对所有客态按自身主二进制原始构建 SDK 版本设置 `spoofSDKVersion`（`LC_BUILD_VERSION.sdk` / `LC_VERSION_MIN_IPHONEOS.version`，最低抬升到 iOS 11）。Gnoix 现对尚未设置该值的客态补齐原始 SDK 伪装，已有值保持不动以减少升级回归。
- 新安装应用的文件选择器兼容修复 `fixFilePicker` / `fixFilePickerNew` / `doSymlinkInbox` 默认与官方一致保持关闭，已有应用保留历史配置并可在兼容设置中手动切换；清空容器数据、删除数据容器或卸载删除数据时会同步清理带 `alis = dataUUID` 标记的系统 Keychain 条目。
- 单开与多任务客态均把 `lcSharedDefaults` / `certificatePassword` 固定到宿主域 UserDefaults 对象，防止 `NUDGuestHooksInit` 替换 `standardUserDefaults` 后证书密码丢失导致 iOS 26+ 误报免 JIT 失败。
- 安装容器时为保留的 `PlugIns/*.appex` 写入独立 `LCAppExtension.plist`（`segCountMismatch`），与官方 `patchGuestExtensions` 对齐。

## 数据兼容

- 继续使用 `Documents/Applications`、`LCAppInfo.plist`、`Documents/Data/Application` 与 `Documents/Tweaks`，与 Build 154 已有容器数据布局一致，不做迁移。
- 官方 LC 新建的容器与 Gnoix 安装器写入的 `LCDataUUID` 互相兼容；未初始化 `LCDataUUID` 的应用会被 Gnoix 扫描器 / 官方 LC 自动补齐。
