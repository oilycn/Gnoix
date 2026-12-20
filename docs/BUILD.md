# 构建与依赖说明（维护者向）

这份文档记录 Gnoix 特有的构建约定。普通开发流程见 `QUICKSTART.md`。

## 1. 环境与目标

- 只能**真机**构建。`Frameworks/LiveContainerShared.framework` 等预编译二进制只有 arm64 设备切片，模拟器会链接失败。
- Xcode 15+，iOS Deployment Target 16.0。

## 2. CocoaPods

```bash
pod install
open Gnoix.xcworkspace
```

- `Pods/` **不再纳入 Git**，克隆后必须执行 `pod install`。
- `Podfile.lock` 仍需提交，保证依赖版本一致。
- 开源版通过 `Config.xcconfig` 自动 `#include?` 可选的 `Config.local.xcconfig`；复制模板即可生效，无需重新执行 `pod install`。
- `pod install` 是幂等的：重复执行只会产生注释级的 pbxproj 变化。

## 3. 全部 Swift 代码在 GnoixHostUI 里

`Gnoix/` 目录通过 Xcode 的 fileSystemSynchronizedGroup 编进 **GnoixHostUI.framework**，主 App 只是一个壳。

因此 GnoixHostUI 必须拿到和 App 一致的 Pods 编译/链接参数。CocoaPods 只会给 Podfile 里显式声明的 target 保留 `baseConfigurationReference`，未声明的 target 会被清空，所以 `Podfile` 的 `post_install` 里有一段逻辑，把 `Pods-Gnoix.*.xcconfig` 的参数同步成 GnoixHostUI 的 build settings。

**注意**：`OTHER_LDFLAGS` 里重复的 `-framework` 会被 Xcode 去重，所以自定义链接参数统一写成 `-Wl,-framework,Name` 的形式。

## 4. 自定义 Framework 的嵌入

不在 Podfile 里的二进制由两处负责：

| 位置 | 内容 |
|---|---|
| `LCContainerModule` target + `Gnoix` **Embed Frameworks** 阶段 | 直接编译 `Vendor/LiveContainer/LiveContainerSwiftUI` 源码（含 Gnoix 桥接），输出 `LCContainerModule.framework` 并嵌入 App 的 `Frameworks/` |
| `Podfile` post_install（改写 `Pods-Gnoix-frameworks.sh` 末尾） | `OpenSSL`、`IDevice`、`LiveContainerShared`、`CydiaSubstrate` → App 的 `Frameworks/` |
| `LiveProcess` target 的 **Embed Frameworks** 阶段 | `TweakLoader.dylib`、`CydiaSubstrate.framework` → `LiveProcess.appex/Frameworks/` |

> **容器 UI 模块同步说明**：`Vendor/LiveContainer/` 仍由 `scripts/sync_lc_core.sh` 固定 commit 更新，但容器 UI 不再嵌入预编译 `LiveContainerSwiftUI.framework`。`Gnoix.xcodeproj` 的 `LCContainerModule` target 通过 fileSystemSynchronizedGroup 直接编译 `Vendor/LiveContainer/LiveContainerSwiftUI` 源码；Gnoix 自己的证书/启动/多任务适配全部放在根目录 `LCContainerModule/` 下，不改上游源码。首次克隆或同步前需先执行 `./scripts/sync_lc_core.sh` 拉取 `Vendor/LiveContainer`（公开仓库的 GitHub Actions 会按 `Frameworks/LC_CORE_VERSION.txt` 自动拉取固定提交源码后再编译）。

> **开源纯宿主构建提示**：开源版 `Podfile` 与 `Gnoix.xcodeproj` 仅包含纯净宿主（`Gnoix` / `GnoixHostUI` / `LiveProcess` / `GnoixShareExtension`）与公开 SDK（`GnoixPluginKit`），不含任何闭源业务插件依赖。免费个人 Apple ID 开发者在 Xcode 真机调试时，可将 `CODE_SIGN_ENTITLEMENTS` 指向 `Gnoix/Gnoix.Contributor.entitlements`。

第二项是**多任务能否正常显示客态界面**的关键：官方 LiveContainer 内核在扩展进程里加载 `TweakLoader.dylib`，它提供 `hook_setDelegate:` 等窗口挂载钩子。缺失时客态进程能起来、场景能连上，但窗口永远白屏。

`build.sh` 打包时也会做同样的拷贝；但 **Xcode 直连运行不会执行 build.sh**，所以必须由 build phase 保证。

## 5. build.sh 与 Xcode 直连的差异

| 步骤 | Xcode 直连 | build.sh |
|---|---|---|
| 签名 | 真实证书 | 仅编译，由侧载工具签名 |
| 自定义二进制 | 由 build phase 拷贝并签名 | 由脚本拷贝 |
| 产物 | DerivedData | `./Gnoix.ipa` |

如果某功能「Xcode 跑不对、正式包正常」（或反之），优先排查这里。

## 6. 已知的构建噪音

- `Copy AppIcons` 脚本每次都会执行（未勾选依赖分析），属于预期。
- `libunicorn.a` 会报「built for newer iOS version」，是预编译产物，可忽略。
- AppIntents 元数据编译在 GnoixHostUI 内，主 App bundle 没有 `Metadata.appintents`，所以启动时会跳过快捷指令参数刷新（见 `AppDelegate`）。

## 7. 密钥与服务端

客户端**不包含任何 R2 / Telegram 密钥**。

- 匿名心跳与 BUG 上报统一发到 Cloudflare Worker（`scripts/cloudflare/`），
  由 Worker 使用服务端密钥写入 R2 并转发 Telegram。
- 本地 `scripts/release_config.env`（已 gitignore）只供发布脚本使用
  （`upload_to_r2.py`、`release_to_tg.sh`），不会进入 App 或仓库。
- 需要同步 GitHub Releases 时，在同一文件里填 `GITHUB_REPO=owner/repo` 与
  `GITHUB_TOKEN=<classic PAT，勾选 repo 权限>`；也可以临时
  `export GITHUB_TOKEN=...`，但 `release_config.env` 里的同名变量会覆盖它。
- 因此即使解包 IPA，也拿不到任何可用的云存储凭据。
- Worker 未部署时：心跳静默跳过、BUG 上报提示失败，其他功能不受影响。
