# Third-Party Licenses & Acknowledgements

Gnoix is built on top of several outstanding open-source projects. We gratefully acknowledge their authors and comply with their respective licenses. Full license texts are provided in the [`Licenses/`](./Licenses/) directory and the root [`LICENSE`](./LICENSE) file.

| Component | Purpose | License | Upstream |
| :--- | :--- | :--- | :--- |
| **LiveContainer** (`LiveContainerShared`, `LiveContainerSwiftUI` → `LCContainerModule`, `LiveProcess`, `TweakLoader`) | iOS on-device app container & multitask execution core | GNU AGPL-3.0 | https://github.com/LiveContainer/LiveContainer |
| **SideStore** (Anisette V3 / on-device refresh protocol concepts) | On-device sideloading & renewal protocol | GNU AGPL-3.0 | https://github.com/SideStore/SideStore |
| **AltSign** (`Gnoix/AutoSign/AltSign`) | Apple Developer API & GrandSlam SRP authentication | MIT | https://github.com/rileytestut/AltSign |
| **LCSwitcher** (`Frameworks/LCSwitcher.dylib`) | Single-task & multitask quick app switcher tweak | MIT | https://github.com/oilycn/LCSwitcher |
| **ZSign** (`Frameworks/ZSign.dylib`) | Mach-O / IPA code signing engine | MIT | https://github.com/zhlynn/zsign |
| **idevice** (`Frameworks/IDevice.framework`) | Rust on-device RemotePairing / RSD / installation & debug proxy | MIT | https://github.com/jkcoxson/idevice |
| **libimobiledevice** (`Frameworks/libimobiledevice.xcframework`) | Apple mobile device communication library | LGPL-2.1 | https://github.com/libimobiledevice/libimobiledevice |
| **OpenSSL** (`Frameworks/OpenSSL.framework`) | Cryptography & TLS primitives | Apache-2.0 | https://github.com/openssl/openssl |
| **CydiaSubstrate (ElleKit stub)** (`Frameworks/CydiaSubstrate.framework`) | Runtime hooking compatibility layer for guest tweaks | BSD-3-Clause | https://github.com/evelyneee/ellekit |
| **Kingfisher** | Asynchronous image downloading & caching | MIT | https://github.com/onevcat/Kingfisher |
| **ZIPFoundation** | Pure-Swift ZIP archive creation & extraction | MIT | https://github.com/weichsel/ZIPFoundation |
| **GnoixPluginKit SDK** (`PluginKit/`) | Public plugin ABI, contracts & entry-point protocols | MIT | This repository (`PluginKit/LICENSE`) |
| **libbox (SagerNet/sing-box)** (`Frameworks/Libbox.xcframework`) | Built-in iOS network proxy Packet Tunnel core | GNU GPL-3.0 (+ §7 Terms) | https://github.com/SagerNet/sing-box |
| **sing-geosite / sing-geoip (.srs)** (`GnoixProxyTunnel/Resources/`) | Lightweight binary routing rule-sets (`geosite-cn.srs`, `geoip-cn.srs`) | GNU GPL-3.0 | https://github.com/SagerNet/sing-geosite |
| **lvguo-core** (`HongGuoPlugin/Vendor/lvguo`) | 红果独立插件的本地分集、取流与本地媒体服务（不包含在开源宿主与官方 IPA 中） | GNU GPL-3.0 | https://github.com/Amor5207/lvguo-core |
| **lara-f2** (`ThreeAppBypassPlugin/Sources/Lara`, 最小化裁剪) | 3 App 突破插件的数据型内核读写、沙盒逃逸与 APFS ownership 实现 | GNU AGPL-3.0（Terminus 衍生部分 GPL-3.0） | https://github.com/Ping-2o/lara-f2 |
| **Gnoix-ThreeAppBypassPlugin** (`ThreeAppBypassPlugin/`) | 无界面 3 App 自动突破插件（宿主 Build 227+ 能力插件） | GNU AGPL-3.0 | https://github.com/oilycn/Gnoix-ThreeAppBypassPlugin |

## License Summary

- The Gnoix host application is licensed under **GNU AGPL-3.0** (see [`LICENSE`](./LICENSE)).
- The `PluginKit` / `GnoixPluginKit` plugin SDK is licensed under **MIT** (see [`PluginKit/LICENSE`](./PluginKit/LICENSE)).
- Full texts of third-party licenses and Apache-2.0 notices are included in [`Licenses/`](./Licenses/):
  - [`Licenses/MIT.txt`](./Licenses/MIT.txt)
  - [`Licenses/BSD-3-Clause.txt`](./Licenses/BSD-3-Clause.txt)
  - [`Licenses/Apache-2.0.txt`](./Licenses/Apache-2.0.txt)
  - [`Licenses/LGPL-2.1.txt`](./Licenses/LGPL-2.1.txt)
  - [`Licenses/GPL-3.0-sing-box.txt`](./Licenses/GPL-3.0-sing-box.txt)
  - [`Licenses/NOTICE.txt`](./Licenses/NOTICE.txt)
- External `.gnoixplugin` modules communicate with the host exclusively through the public ABI-stable `GnoixPluginKit` interface (`PluginKit/`).
