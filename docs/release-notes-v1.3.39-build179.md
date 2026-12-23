# Gnoix v1.3.39（Build 179）修复版

本版本在 Build 178 的修复基础上，补上上游 1.3.39 发布说明中的 **免 VPN 续签 early eof 心跳修复**，并提供可直接交给自签工具处理的 IPA。

## 本版新增修复

- **免 VPN 续签 `early eof`**：原生 Lockdown 62078 路径现在会自动建立并复用 `com.apple.mobile.heartbeat` 心跳；同一配对身份下不会重复创建心跳。旧心跳已退出或配对文件变化时会重建；misagent 首次被旧心跳拖断时，会强制丢弃旧心跳、重新建立 provider 与心跳，再重试一次（不重试明确的 `InvalidHostID`）。
- 续签描述文件注入期间增加活动操作保护，避免网络变化清理与正在使用的原生心跳/隧道互相打断。

## Build 178 已包含的修复

- **蜂窝网络 + 个人热点免回环安装闪退**：修复安装期间网络变化 / 心跳退出异步释放 RSD、AFC、installation_proxy 句柄的竞态，并补强 Bonjour 发现器。
- **GnoixPair 配对文件快速失效**：根因是旧版 GnoixPair 未把新 Host 配对记录写入 Windows 本机 usbmuxd，重新插回电脑数据线后 Apple 服务套用旧记录，替换了设备端的新 HostID。Gnoix 已更正提示与说明；Windows 用户必须使用 **GnoixPair v1.0.2** 重新生成配对文件：[GnoixPair v1.0.2](https://github.com/Movesxml/GnoixPair/releases/tag/v1.0.2)。
- **IPA 图标读取错误 / 读不到**：优先读取 `Info.plist` 声明的图标，限定主 `.app` 根目录，支持 `Assets.car`、JPEG、WebP 和高分辨率候选。
- **安装前修改应用名不生效**：同时覆盖主 `Info.plist` 与所有本地化 `InfoPlist.strings`，覆盖容器、官方签名和 SideSigner 通道；只改显示名称。

## 安装包说明

- 文件名：`Gnoix_v1.3.39_build179.ipa`，另附同名 `.sha256` 校验文件。
- 只包含 Ad-Hoc 代码签名，**不含描述文件、不含 Apple 开发者签名**，需要自行用 Apple ID 或证书重签后安装（适用于 Gnoix、AltStore、SideStore、Sideloadly 等自签流程）。
- 使用内置的 `build.sh ipa` 发布流程构建；CI 检查 IPA ZIP 完整性、`Payload/Gnoix.app`、版本号 `1.3.39`、Build `179`、Bundle ID `cn.oily.gnoix`、arm64 主程序、`LiveProcess.appex` 及 Ad-Hoc 签名。
- CI 同时执行 Debug 测试目标构建、Release 打包、IPA 结构校验与 GitHub Release 发布。

## 已知使用要求

- 配对问题若已在旧版 GnoixPair 下触发，手机端无法原地修复，必须使用 GnoixPair v1.0.2 重新配对并导出新文件。
- 自签后的 IPA 是否能安装仍取决于你的证书、描述文件和设备 UDID；若桌面已有同 Bundle ID 应用，需要先处理签名冲突。
- 本轮环境没有可连接的 iPhone，心跳续签修复已通过编译和打包验证，但真实设备上的长期续签、Windows 拔插重连后的配对保持仍需实测。
