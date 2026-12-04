# Security Policy / 安全策略

## Supported Versions / 支持范围

仅最新正式版获得安全修复。请先确认问题能在最新 Release 上复现。

| Version | Supported |
| :--- | :--- |
| 最新正式版（latest release） | ✅ |
| 更早版本 | ❌ |

## Reporting a Vulnerability / 报告漏洞

**请不要在公开 Issue 中披露未修复的安全问题。**

优先使用 GitHub 私密漏洞报告：

- https://github.com/oilycn/Gnoix/security/advisories/new

如果不方便使用 GitHub，可先发一封不含利用细节的邮件到 `i@oily.cn`，说明受影响版本与联系方式，维护者会回复安全渠道。

报告时请尽量包含：

- 受影响版本 / Build
- 复现步骤或最小 PoC
- 影响范围（宿主、PluginKit、签名流程、插件加载等）
- 是否已在公开渠道出现

## Scope / 范围

以下问题在受理范围内：

- 宿主 `Gnoix/` 与 `PluginKit/` 的代码漏洞
- 插件加载、签名、证书与配对文件处理中的安全问题
- 更新下载与安装链路（R2 / GitHub Release / 加速节点）的完整性问题
- 敏感信息泄露（密钥、Token、证书、设备标识）

以下通常不在范围内：

- 第三方 `.gnoixplugin` 插件自身的实现问题（请反馈给对应插件作者）
- 用户自行配置的 Anisette / 代理 / 自签服务
- 需要已越狱设备或物理接触设备才能触发的问题（除非能进一步提权）
- 社会工程与 Apple ID 账号本身的安全问题

## Secret Handling / 密钥与凭据

- 本仓库不包含任何 `.p12` / `.p8` / `.key` / `.mobileprovision`，也不包含 R2、Telegram、GitHub Token。
- 发布流水线使用本地 `scripts/release_config.env`（已被 gitignore），请勿提交。
- 第三方插件不得把内容解密密钥、接口签名密钥或账号凭据硬编码进公开仓库；这类数据应留在私有插件或服务端。
- 若怀疑凭据已泄露，请立即在对应平台轮换，并同时提交私密安全报告。

## Disclosure / 披露

维护者会在确认修复后协调公开披露时间，并在 Release Notes 中致谢（如报告者同意）。
