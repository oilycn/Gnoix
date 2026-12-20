#!/usr/bin/env python3
"""
把官方 LiveContainer 的 Localizable.xcstrings 合并进 Gnoix 的 Localizable.xcstrings。

原则：
- 只补充 Gnoix 中不存在的 key（Gnoix 自有文案优先，避免被上游覆盖）；
- 保留 LC 新增的全部语言翻译；
- 由 scripts/sync_lc_core.sh 在同步上游源码时自动调用，避免手工维护分叉。
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LC_STRINGS = ROOT / "Vendor/LiveContainer/Resources/Localizable.xcstrings"
GNOIX_STRINGS = ROOT / "Gnoix/Resources/Localizable.xcstrings"


def main() -> int:
    if not LC_STRINGS.exists():
        print(f"⚠️ 未找到上游本地化文件，跳过合并: {LC_STRINGS}")
        return 0
    if not GNOIX_STRINGS.exists():
        print(f"❌ 未找到 Gnoix 本地化文件: {GNOIX_STRINGS}", file=sys.stderr)
        return 1

    lc_data = json.loads(LC_STRINGS.read_text(encoding="utf-8"))
    gnoix_data = json.loads(GNOIX_STRINGS.read_text(encoding="utf-8"))
    gnoix_strings = gnoix_data.setdefault("strings", {})

    added = 0
    updated = 0
    for key, entry in (lc_data.get("strings") or {}).items():
        if key not in gnoix_strings:
            gnoix_strings[key] = entry
            added += 1
        else:
            # 已有 key 不覆盖 Gnoix 文案，但补齐缺失语言，便于上游新增翻译自动生效。
            existing_locs = gnoix_strings[key].setdefault("localizations", {})
            for lang, loc in (entry.get("localizations") or {}).items():
                if lang not in existing_locs:
                    existing_locs[lang] = loc
                    updated += 1

    GNOIX_STRINGS.write_text(
        json.dumps(gnoix_data, ensure_ascii=False, indent=2, separators=(",", " : ")) + "\n",
        encoding="utf-8",
    )
    print(f"✅ LiveContainer 本地化已合并: 新增 {added} 条 key，补充 {updated} 条语言翻译")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
