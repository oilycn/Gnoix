# Gnoix PluginKit（插件接口开放仓库）

官方网址：https://gnoix.com

> 本仓库当前开源 **Gnoix 插件接口与契约层（`PluginKit` / `GnoixPluginKit`）**，供第三方开发者对接并开发 `.gnoixplugin` 扩展模块；宿主主工程暂未开源。

---

## 目录说明

- `PluginKit/Plugin/` — 插件加载入口与清单契约
  - `GnoixPluginEntryPoint.swift`：`@objc(GnoixPluginEntryPoint)` 插件注册入口协议
  - `GnoixPluginManifest.swift`：`manifest.json` 插件清单数据结构
- `PluginKit/Contract/` — 宿主与插件之间的稳定 ABI 通信契约（已启用 Swift Library Evolution `BUILD_LIBRARY_FOR_DISTRIBUTION = YES`）
  - `GnoixModule.swift` / `GnoixModuleContext.swift` / `ModuleRegistry.swift`：模块定义、生命周期与注册表
  - `ModuleSettingsRegistry.swift` / `ModuleBackup.swift`：模块独立设置项与备份导出契约
  - `GnoixHostRouting.swift` / `GnoixCrossModuleEvents.swift` / `GnoixNavNotification.swift`：宿主路由与跨模块事件总线
  - `ThemeManager.swift` / `LanguageManager.swift` / `StorageManager.swift` / `SecureStore.swift` / `UserPreferencesManager.swift` 等基础服务契约

---

## 快速接入示例

### 1. 实现插件入口类

```swift
import Foundation
import GnoixPluginKit

@objc(MyCustomPluginEntry)
@MainActor
public final class MyCustomPluginEntry: NSObject, GnoixPluginEntryPoint {
    public static func register() {
        ModuleRegistry.shared.register(MyCustomModule())
    }
}
```

### 2. 编写 `manifest.json`

每个 `.gnoixplugin` 插件包（或目录）包含 `manifest.json` 与编译后的动态库（`.framework` / `.dylib`）：

```json
{
  "id": "my_custom_plugin",
  "name": "示例插件",
  "version": "1.0.0",
  "apiVersion": 1,
  "entryClass": "MyCustomPluginEntry",
  "binaryPath": "MyCustomPlugin.framework/MyCustomPlugin",
  "author": "YourName",
  "details": "自定义 Gnoix 功能模块"
}
```

---

## 配套文档教程

- [Anisette 服务简便搭建](./Anisette服务简便搭建.md)
- [Gnoix 视频源开发指南与技术说明文档](./Gnoix视频源开发指南与技术说明文档.md)
