# Gnoix v1.3.39（Build 178）修复版

本版本修复了 1.3.39 反馈的四个问题，并提供可直接交给自签工具处理的 IPA。

## 主要修复

- **蜂窝网络 + 个人热点免回环安装闪退**：安装期间网络变化或心跳退出不再异步释放正在使用的 RSD / AFC / installation_proxy 句柄，并补强 Bonjour 发现器的线程与重复实例问题。
- **GnoixPair 配对文件快速失效**：真正根因是旧版 GnoixPair 未把新 Host 配对记录写入 Windows 本机 usbmuxd，重新插回电脑数据线后 Apple 服务套用旧记录，导致设备端新 HostID 被替换。Gnoix 已更正提示与说明；Windows 用户必须改用 **GnoixPair v1.0.2** 重新生成配对文件：[GnoixPair v1.0.2](https://github.com/Movesxml/GnoixPair/releases/tag/v1.0.2)。
- **IPA 图标读取错误 / 读不到**：优先读取 `Info.plist` 声明的图标，限定主 `.app` 根目录避免误取扩展图标，支持 `Assets.car`、JPEG、WebP 和高分辨率候选。
- **安装前修改应用名不生效**：同时覆盖主 `Info.plist` 与所有本地化 `InfoPlist.strings`，覆盖容器、官方签名和 SideSigner 通道；只改显示名称。

## 安装包说明

- 文件名：`Gnoix_v1.3.39_build178.ipa`，另附同名 `.sha256` 校验文件。
- 只包含 Ad-Hoc 代码签名，**不含描述文件、不含 Apple 开发者签名**，需要自行用 Apple ID 或证书重签后安装（适用于 Gnoix、AltStore、SideStore、Sideloadly 等自签流程）。
- 使用内置的 `build.sh ipa` 发布流程构建；CI 已检查 IPA ZIP 完整性、`Payload/Gnoix.app`、版本号 `1.3.39`、Build `178`、Bundle ID `cn.oily.gnoix`、arm64 主程序、`LiveProcess.appex` 及 Ad-Hoc 签名。
- Xcode Debug 测试目标构建与 Release 打包均通过。
- GnoixPair v1.0.2 的 Go 单元测试和跨平台构建通过；如仍在使用旧版 GnoixPair 生成的文件，请重新生成一份，旧文件无法在手机端单独恢复。

## 已知使用要求

- 配对问题若已在旧版 GnoixPair 下触发，手机端无法原地修复，必须使用 GnoixPair v1.0.2 重新配对并导出新文件。
- 自签后的 IPA 是否能安装仍取决于你的证书、描述文件和设备 UDID；若桌面已有同 Bundle ID 应用，需要先处理签名冲突。
- 真机安装与 Windows 拔插重连后的配对保持仍需设备实测。
