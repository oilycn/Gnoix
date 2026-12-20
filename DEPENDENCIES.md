# Dependencies & Prebuilt Binaries

This document lists all external dependencies used by the open-source Gnoix host and explains how to obtain or rebuild every prebuilt binary under `Frameworks/`.

## 1. CocoaPods Dependencies (`Podfile`)

Installed via `pod install`:

- **Kingfisher** (MIT) — Image downloading & caching
- **ZIPFoundation** (MIT) — Pure-Swift ZIP archive support

## 2. Prebuilt Frameworks & Dylibs (`Frameworks/`)

| Artifact | Upstream Source | License | How to Sync / Rebuild |
| :--- | :--- | :--- | :--- |
| `LiveContainerShared.framework` / `TweakLoader.dylib` / `TestJITLess.dylib` | https://github.com/LiveContainer/LiveContainer | GNU AGPL-3.0 | Pinned commit recorded in [`Frameworks/LC_CORE_VERSION.txt`](./Frameworks/LC_CORE_VERSION.txt). Run [`scripts/sync_lc_core.sh`](./scripts/sync_lc_core.sh) to fetch the exact upstream source and rebuild. |
| `LCContainerModule.framework`（构建产物，源码位于 `Vendor/LiveContainer/LiveContainerSwiftUI`） | https://github.com/LiveContainer/LiveContainer | GNU AGPL-3.0 | Synced with the same pinned commit; compiled directly by the `LCContainerModule` target instead of embedding a prebuilt `LiveContainerSwiftUI.framework`. |
| `CydiaSubstrate.framework` | https://github.com/evelyneee/ellekit | BSD-3-Clause | Bundled via LiveContainer core sync (`scripts/sync_lc_core.sh`). |
| `LCSwitcher.dylib` | https://github.com/oilycn/LCSwitcher | MIT | Standalone open-source tweak repository. |
| `ZSign.dylib` | https://github.com/zhlynn/zsign | MIT | Built as arm64 iOS dynamic library from upstream zsign. |
| `IDevice.framework` | https://github.com/jkcoxson/idevice | MIT | Built from upstream Rust `idevice` FFI crate (`arm64-apple-ios`). |
| `libimobiledevice.xcframework` | https://github.com/libimobiledevice/libimobiledevice | LGPL-2.1 | Cross-compiled static/dynamic XCFramework for iOS arm64. |
| `OpenSSL.framework` | https://github.com/openssl/openssl | Apache-2.0 | Cross-compiled OpenSSL 3.x for iOS arm64. |
| `Libbox.xcframework` | https://github.com/SagerNet/sing-box | GNU GPL-3.0 (+ §7 Terms) | Pinned tag/commit recorded in [`Frameworks/LIBBOX_VERSION.txt`](./Frameworks/LIBBOX_VERSION.txt). Run [`scripts/build_libbox.sh`](./scripts/build_libbox.sh) to rebuild from upstream Go source (`ios/arm64`) and sync binary `.srs` rule-sets. |

## 3. Private Keys & Certificates Policy

No `.p12`, `.p8`, `.key`, or `.mobileprovision` private credential files are shipped in the open-source repository. Local OTA/loopback TLS certificates (if used for local HTTPS manifest serving) must be generated locally by the builder or provided at runtime.

The host does not ship third-party content decryption keys. `AutoDecryptImageProcessor` exposes a runtime `registerKey` hook, and `.gnoixplugin` modules are responsible for registering any key they are authorized to use.

## 4. LGPL-2.1 Compliance (`libimobiledevice`)

`Frameworks/libimobiledevice.xcframework` is statically linked under LGPL-2.1. To keep the library relinkable:

- The unmodified upstream source is available at https://github.com/libimobiledevice/libimobiledevice. The shipped `arm64` slice is cross-compiled from that source with the upstream `configure`/`make` flow (see the upstream README); no Gnoix-specific patches are applied.
- If you distribute a modified version of the library, publish the modified source and the object files/build artifacts needed to relink it.
- The library is used unmodified in official builds; no Gnoix-specific patches are applied.

## 5. Prebuilt Binary Signatures

Some prebuilt artifacts may carry the upstream maintainer's code signature (for example, `OpenSSL.framework` built by a third party). Apache-2.0 and the other upstream licenses permit redistribution, but the signature does **not** imply endorsement by that maintainer. The release pipeline re-signs every embedded framework and dylib ad-hoc before packaging the IPA.

