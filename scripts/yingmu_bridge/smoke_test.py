#!/usr/bin/env python3
"""影幕桥接冒烟测试。

用法:
  python3 scripts/yingmu_bridge/smoke_test.py --base http://10.10.10.222:9980
  YINGMU_BRIDGE_TOKEN=... python3 scripts/yingmu_bridge/smoke_test.py --base http://10.10.10.253:9980

测试内容:
  /health、按需预热 /warm、Token 拒绝、搜索、重复搜索缓存、详情、播放解析、/batch
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_SPIDER = (
    "https://nos.netease.com/vcloud-statistic/nrtc/"
    "18d5d81c-476f-40ad-8f2d-408375d5edd6.png;md5;"
    "d3ad3d3b1201404e70f7a6617d7e5f6b"
)
DEFAULT_TOKEN = "yingmu-bridge-7f3c9a1e2b6d4c80"


def request(base: str, path: str, token: str, params: dict | None = None, body: dict | None = None):
    url = base.rstrip("/") + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    data = None
    headers = {"Accept": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    if body is not None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers)
    started = time.time()
    with urllib.request.urlopen(req, timeout=90) as response:
        payload = json.loads(response.read())
    return payload, round(time.time() - started, 2)


def source(key: str, api: str, ext: str, spider: str) -> dict:
    return {"key": key, "api": api, "ext": ext, "spider": spider}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default=os.environ.get("YINGMU_BRIDGE_URL", "http://127.0.0.1:9980"))
    parser.add_argument("--token", default=os.environ.get("YINGMU_BRIDGE_TOKEN", DEFAULT_TOKEN))
    parser.add_argument("--spider", default=DEFAULT_SPIDER)
    parser.add_argument("--keyword", default="庆余年")
    args = parser.parse_args()

    base, token, spider = args.base, args.token, args.spider
    ok = True

    health, elapsed = request(base, "/health", "")
    print(f"[health] {elapsed}s ok={health.get('ok')} java={health.get('java')} warming={health.get('warming')}")
    ok = ok and bool(health.get("ok")) and bool(health.get("java"))

    if token:
        warm, elapsed = request(base, "/warm", token)
        print(f"[warm] {elapsed}s ok={warm.get('ok')} started={warm.get('warming')}")
        ok = ok and bool(warm.get("ok"))

    if token:
        try:
            request(base, "/t4", "", {"api": "csp_GuaziAmns", "key": "Guazi", "ext": "Guazi", "spider": spider, "wd": "test"})
            print("[auth] 401 未生效")
            ok = False
        except urllib.error.HTTPError as exc:
            print(f"[auth] no-token -> HTTP {exc.code}")

    guazi = source("Guazi", "csp_GuaziAmns", "Guazi", spider)
    search, elapsed = request(base, "/t4", token, {**guazi, "wd": args.keyword, "pg": "1"})
    count = len(search.get("list") or [])
    print(f"[search] {elapsed}s list={count}")
    ok = ok and count > 0

    _, cached_elapsed = request(base, "/t4", token, {**guazi, "wd": args.keyword, "pg": "1"})
    print(f"[cache] {cached_elapsed}s")
    ok = ok and cached_elapsed < elapsed

    first = (search.get("list") or [{}])[0]
    detail, elapsed = request(base, "/t4", token, {**guazi, "ac": "detail", "ids": str(first.get("vod_id"))})
    detail_item = (detail.get("list") or [{}])[0]
    episodes = [item for item in (detail_item.get("vod_play_url") or "").split("#") if item]
    print(f"[detail] {elapsed}s name={detail_item.get('vod_name')} episodes={len(episodes)}")
    ok = ok and len(episodes) > 0

    if episodes:
        play_url = episodes[0].split("$", 1)[-1]
        play, elapsed = request(base, "/t4", token, {**guazi, "play": play_url, "flag": ""})
        print(f"[play] {elapsed}s url={str(play.get('url', ''))[:80]}")
        ok = ok and bool(play.get("url"))

    batch_body = {
        "wd": args.keyword,
        "sources": [
            guazi,
            source("AppPtbJuzhi", "csp_AppPtbAmns", "Juzhi", spider),
        ],
    }
    batch, elapsed = request(base, "/batch", token, body=batch_body)
    results = batch.get("results") or []
    print(f"[batch] {elapsed}s results={[(item.get('key'), item.get('status')) for item in results]}")
    ok = ok and len(results) == 2 and all(item.get("status") == 200 for item in results)

    print("[result]", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
