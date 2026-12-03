# Dependencies & Prebuilt Binaries

This document lists all external dependencies used by the open-source Gnoix host and explains how to obtain or rebuild every prebuilt binary under `Frameworks/`.

## 1. CocoaPods Dependencies (`Podfile`)

Installed via `pod install`:

- **Kingfisher** (MIT) — Image downloading & caching
- **ZIPFoundation** (MIT) — Pure-Swift ZIP archive support

## 2. Prebuilt Frameworks & Dylibs (`Frameworks/`)

| Artifact | Upstream Source | License | How to Sync / Rebuild |
| :--- | :--- | :--- | :--- |
| `LiveContainerShared.framework` / `LiveContainerSwiftUI.framework` / `TweakLoader.dylib` / `TestJITLess.dylib` | https://github.com/LiveContainer/LiveContainer | GNU AGPL-3.0 | Pinned commit recorded in [`Frameworks/LC_CORE_VERSION.txt`](./Frameworks/LC_CORE_VERSION.txt). Run [`scripts/sync_lc_core.sh`](./scripts/sync_lc_core.sh) to fetch the exact upstream source and rebuild. |
| `CydiaSubstrate.framework` | https://github.com/evelyneee/ellekit | BSD-3-Clause | Bundled via LiveContainer core sync (`scripts/sync_lc_core.sh`). |
| `LCSwitcher.dylib` | https://github.com/oilycn/LCSwitcher | MIT | Standalone open-source tweak repository. |
| `ZSign.dylib` | https://github.com/zhlynn/zsign | MIT | Built as arm64 iOS dynamic library from upstream zsign. |
| `IDevice.framework` | https://github.com/jkcoxson/idevice | MIT | Built from upstream Rust `idevice` FFI crate (`arm64-apple-ios`). |
| `libimobiledevice.xcframework` | https://github.com/libimobiledevice/libimobiledevice | LGPL-2.1 | Cross-compiled static/dynamic XCFramework for iOS arm64. |
| `OpenSSL.framework` | https://github.com/openssl/openssl | Apache-2.0 | Cross-compiled OpenSSL 3.x for iOS arm64. |

## 3. Private Keys & Certificates Policy

No `.p12`, `.p8`, `.key`, or `.mobileprovision` private credential files are shipped in the open-source repository. Local OTA/loopback TLS certificates (if used for local HTTPS manifest serving) must be generated locally by the builder or provided at runtime.
