#!/usr/bin/env python3
"""
影幕 Mac JAR 运行时桥接。

在常开的 Mac 上运行 Yingxia 的 JavaHost（OpenJDK + unidbg/Unicorn），
把 TVBox JAR/csp_ 源包装成影幕认识的 T4 HTTP 接口：

  GET  /health
  GET  /t4?ac=...&t=...&pg=...&wd=...&ids=...&play=...&flag=...&api=csp_Xxx&key=...&ext=...&spider=...

用法:
  python3 scripts/yingmu_bridge/bridge.py --host 0.0.0.0 --port 9980

首次使用先运行:
  scripts/yingmu_bridge/setup.sh

依赖:
  - macOS / Linux
  - JDK 17+（推荐 21）
  - Python 3.9+
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import http.client
import json
import os
import re
import select
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent
REPO_ROOT = ROOT.parents[1]
BUILD_ROOT = Path(os.environ.get("YINGMU_BRIDGE_BUILD", REPO_ROOT / "build" / "yingmu-bridge"))
HOST_JAR = BUILD_ROOT / "host.jar"
LIB_DIR = BUILD_ROOT / "lib"
CACHE_ROOT = Path(os.environ.get("YINGMU_BRIDGE_CACHE", BUILD_ROOT / "cache"))
BRIDGE_VERSION = "1.5"
MAX_JAR_BYTES = int(os.environ.get("YINGMU_BRIDGE_MAX_JAR_MB", "64")) * 1024 * 1024
ALLOWED_JAR_HOSTS = {
    item.strip().lower()
    for item in os.environ.get("YINGMU_BRIDGE_ALLOWED_JAR_HOSTS", "").split(",")
    if item.strip()
}
REQUEST_STATS_LOCK = threading.Lock()
REQUEST_STATS = {"active": 0, "waiting": 0, "completed": 0, "failed": 0}


def log(*args):
    print(time.strftime("%H:%M:%S"), *args, file=sys.stderr, flush=True)


def stable_hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def public_base_from(headers, server_port: int) -> str:
    """推导反向代理后的对外地址，避免 /upstream 写死 http://。

    支持标准 Forwarded，以及 Nginx/Cloudflare 常用的 X-Forwarded-Proto/Host。
    """
    proto = ""
    host = ""
    forwarded = (headers.get("Forwarded") or "").split(",", 1)[0]
    for part in forwarded.split(";"):
        key, _, value = part.strip().partition("=")
        key = key.strip().lower()
        value = value.strip().strip('"')
        if key == "proto":
            proto = value.lower()
        elif key == "host" and value:
            host = value
    if not proto:
        proto = (headers.get("X-Forwarded-Proto") or "").split(",", 1)[0].strip().lower()
    if not host:
        host = (headers.get("X-Forwarded-Host") or "").split(",", 1)[0].strip()
    if not host:
        host = (headers.get("Host") or f"127.0.0.1:{server_port}").strip()
    if proto not in ("http", "https"):
        proto = "https" if host.endswith(":443") else "http"
    if proto == "https" and host.endswith(":443"):
        host = host[:-4]
    return f"{proto}://{host}"


def sanitize(name: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "_", name)[:80]
    return cleaned or "site"


class JavaHost:
    def __init__(self):
        if not HOST_JAR.is_file():
            raise SystemExit(f"缺少 {HOST_JAR}，请先运行 scripts/yingmu_bridge/setup.sh")
        if not LIB_DIR.is_dir():
            raise SystemExit(f"缺少 {LIB_DIR}，请先运行 scripts/yingmu_bridge/setup.sh")
        self.root = Path(tempfile.mkdtemp(prefix="yingmu-host-"))
        (self.root / "responses").mkdir(parents=True, exist_ok=True)
        classpath = f"{HOST_JAR}:{LIB_DIR}/*"
        xmx = os.environ.get("YINGMU_BRIDGE_XMX", "2g")
        java = os.environ.get("YINGMU_BRIDGE_JAVA", "java")
        self.proc = subprocess.Popen(
            [java, f"-Xmx{xmx}", "-cp", classpath, "tvbox.runtime.ProcessHost", str(self.root)],
            stdin=subprocess.PIPE,
            stdout=sys.stderr,
            stderr=sys.stderr,
            text=True,
            bufsize=1,
        )
        self.lock = threading.Lock()
        self.started_at = time.time()
        self.last_ok = 0.0
        self.last_error = ""
        self.consecutive_timeouts = 0
        # 响应文件出现时用它唤醒所有等待者，避免每个请求各自轮询磁盘。
        self._response_cond = threading.Condition()
        for _ in range(300):
            if (self.root / "ready.json").is_file():
                self.last_ok = time.time()
                log("JavaHost ready")
                threading.Thread(target=self._watch_responses, name="host-responses", daemon=True).start()
                return
            if self.proc.poll() is not None:
                raise SystemExit(f"JavaHost 退出，code={self.proc.returncode}")
            time.sleep(0.1)
        raise SystemExit("JavaHost 启动超时")

    def _watch_responses(self) -> None:
        """监听 responses 目录，文件一出现就唤醒等待者。

        macOS 用 kqueue 目录事件，其它平台退化成单线程 20ms 轮询；
        无论哪种，都只有这一个线程碰磁盘，不再每个请求各轮询一次。
        """
        directory = self.root / "responses"
        kq = None
        dirfd = None
        if hasattr(select, "kqueue"):
            try:
                dirfd = os.open(directory, os.O_RDONLY)
                kq = select.kqueue()
                event = select.kevent(
                    dirfd,
                    filter=select.KQ_FILTER_VNODE,
                    flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                    fflags=select.KQ_NOTE_WRITE,
                )
                kq.control([event], 0, 0)
            except Exception as exc:
                log("响应监听降级为轮询:", repr(exc))
                if kq is not None:
                    kq.close()
                    kq = None
                if dirfd is not None:
                    os.close(dirfd)
                    dirfd = None
        try:
            while True:
                try:
                    if kq is not None:
                        kq.control(None, 1, 0.5)
                    else:
                        time.sleep(0.02)
                except Exception:
                    kq = None
                with self._response_cond:
                    self._response_cond.notify_all()
        finally:
            if kq is not None:
                kq.close()
            if dirfd is not None:
                os.close(dirfd)

    def request(self, payload: dict, timeout: float = 180.0) -> dict:
        rid = str(uuid.uuid4())
        command = json.dumps({"id": rid, "input": payload}, ensure_ascii=False)
        with self.lock:
            if self.proc.poll() is not None:
                raise RuntimeError(f"JavaHost 已退出，code={self.proc.returncode}")
            self.proc.stdin.write(command + "\n")
            self.proc.stdin.flush()
        response_path = self.root / "responses" / f"{rid}.json"
        deadline = time.time() + timeout
        with self._response_cond:
            while not response_path.is_file():
                remaining = deadline - time.time()
                if remaining <= 0:
                    break
                if self.proc.poll() is not None:
                    break
                # 事件驱动：不加超时轮询，文件出现时由监听线程 notify_all。
                self._response_cond.wait(min(remaining, 0.5))
        if response_path.is_file():
            try:
                text = response_path.read_text(encoding="utf-8")
            finally:
                response_path.unlink(missing_ok=True)
            self.last_ok = time.time()
            self.last_error = ""
            self.consecutive_timeouts = 0
            return json.loads(text)
        if self.proc.poll() is not None:
            self.last_error = f"JavaHost 已退出，code={self.proc.returncode}"
            raise RuntimeError(self.last_error)
        self.last_error = f"插件请求超时（{timeout:.0f}s）"
        self.consecutive_timeouts += 1
        # 稍后清理 JavaHost 迟到的响应文件，避免目录里堆积。
        def _cleanup_late(path: Path):
            time.sleep(30)
            path.unlink(missing_ok=True)
        threading.Thread(target=_cleanup_late, args=(response_path,), daemon=True).start()
        raise TimeoutError(self.last_error)

    def is_alive(self) -> bool:
        return self.proc.poll() is None

    def snapshot(self) -> dict:
        return {
            "alive": self.is_alive(),
            "uptime": int(time.time() - self.started_at),
            "lastOk": int(self.last_ok) if self.last_ok else 0,
            "lastError": self.last_error,
            "timeouts": self.consecutive_timeouts,
        }

    def close(self):
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.terminate()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()


class JarCache:
    def __init__(self):
        self.dir = CACHE_ROOT / "jars"
        self.dir.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()

    def resolve(self, raw: str) -> Path:
        if not raw:
            raise ValueError("请求缺少 spider/jar 地址")
        # TVBox 的 spider 地址形如 https://host/spider.jar;md5;abcdef。
        # md5 是上游内容指纹，必须参与缓存键：上游一更新 md5 就变，否则会永远用旧 JAR。
        base, _, tail = raw.partition(";md5;")
        url = base.strip()
        digest = tail.split(";", 1)[0].strip().lower()
        parsed = urllib.parse.urlparse(url)
        if parsed.scheme not in ("http", "https"):
            raise ValueError(f"不支持的 JAR 地址: {url}")
        host = (parsed.hostname or "").lower()
        if ALLOWED_JAR_HOSTS and host not in ALLOWED_JAR_HOSTS:
            raise ValueError(f"JAR 域名不在白名单: {host}")
        url_key = stable_hash(url)
        key = f"{url_key}-{digest[:12]}" if digest else url_key
        target = self.dir / f"{key}.jar"
        with self.lock:
            # 同一 URL 的旧版本（含无 md5 的旧命名）只保留当前这份。
            if digest:
                for stale in self.dir.glob(f"{url_key}-*.jar"):
                    if stale != target:
                        stale.unlink(missing_ok=True)
                # 旧版本无 md5 命名（{hash}.jar）不会再被用到，顺手清掉。
                (self.dir / f"{url_key}.jar").unlink(missing_ok=True)
            if target.is_file() and target.stat().st_size > 0:
                return target
            log("下载 JAR:", url, ("md5=" + digest) if digest else "")
            req = urllib.request.Request(url, headers={"User-Agent": "okhttp/4.12.0"})
            with urllib.request.urlopen(req, timeout=60) as response:
                data = response.read()
            if len(data) < 1024:
                raise ValueError(f"JAR 下载内容过小: {len(data)} 字节")
            if digest:
                actual = hashlib.md5(data).hexdigest()
                if actual != digest:
                    # 上游偶尔会写错 md5：只告警，不拒绝，避免整源不可用。
                    log("JAR md5 不一致:", url, "声明", digest, "实际", actual)
            tmp = target.with_suffix(".part")
            tmp.write_bytes(data)
            tmp.replace(target)
            log("JAR 已缓存:", target, len(data), "bytes")
            return target


class ResponseCache:
    """桥接侧 TTL 缓存 + 相同请求合并。"""

    def __init__(self):
        self.lock = threading.Lock()
        self.data: dict[str, tuple[float, int, dict]] = {}
        self.inflight: dict[str, threading.Event] = {}
        self.memory_limit = 512

    @staticmethod
    def key(query: dict[str, str], public_base: str = "") -> str:
        fields = ("api", "key", "ext", "spider", "ac", "t", "pg", "wd", "ids", "play", "flag")
        raw = "|".join(f"{name}={query.get(name, '')}" for name in fields)
        return stable_hash(raw + "|base=" + public_base)

    @staticmethod
    def ttl(query: dict[str, str]) -> float:
        if query.get("play"):
            return 60
        if query.get("wd"):
            return 300
        if query.get("ids"):
            return 600
        return 120

    def get(self, key: str):
        with self.lock:
            entry = self.data.get(key)
            if entry and entry[0] > time.time():
                return entry[1], entry[2]
            if entry:
                self.data.pop(key, None)
        return None

    def begin(self, key: str):
        with self.lock:
            entry = self.data.get(key)
            if entry and entry[0] > time.time():
                return False, None, (entry[1], entry[2])
            event = self.inflight.get(key)
            if event is not None:
                return False, event, None
            event = threading.Event()
            self.inflight[key] = event
            return True, event, None

    def finish(self, key: str, status: int, payload: dict, ttl: float = 300):
        with self.lock:
            if status == 200 or status == 502:
                effective_ttl = ttl if status == 200 else min(ttl, 5)
                self.data[key] = (time.time() + effective_ttl, status, payload)
                if len(self.data) > self.memory_limit:
                    now = time.time()
                    self.data = {k: v for k, v in self.data.items() if v[0] > now}
            event = self.inflight.pop(key, None)
            if event:
                event.set()

    def abort(self, key: str):
        with self.lock:
            event = self.inflight.pop(key, None)
            if event:
                event.set()




class Bridge:
    def __init__(self, host: JavaHost, token: str = ""):
        self.host = host
        self.token = token
        self.jars = JarCache()
        self.detail_ids: dict[str, str] = {}
        self.lock = threading.Lock()
        self.sources_file = CACHE_ROOT / "last_sources.json"
        self.metrics_file = CACHE_ROOT / "metrics.json"
        self.cache = ResponseCache()
        self.metrics: dict[str, dict] = {}
        self._last_source_save = 0.0
        self._last_metrics_save = 0.0
        self._warm_lock = threading.Lock()
        self._warming = False
        # 已经成功跑过一次的 api：这些源才用 8 秒快速放弃，冷启动放宽到 20 秒。
        self._loaded_apis: set[str] = set()
        # 每个源最近的成功耗时（EMA），用来给不同机器自适应搜索超时。
        self._api_latency: dict[str, float] = {}
        try:
            loaded = json.loads(self.metrics_file.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                self.metrics = loaded
        except Exception:
            pass

    def record_metric(self, query: dict[str, str], success: bool, elapsed: float, error: str = "") -> None:
        name = (query.get("key") or query.get("api") or "unknown").strip()
        with self.lock:
            item = self.metrics.get(name) or {
                "success": 0, "failure": 0, "totalLatency": 0.0,
                "lastLatency": 0.0, "lastError": "", "lastSeen": 0,
            }
            if success:
                item["success"] += 1
                item["totalLatency"] = float(item.get("totalLatency", 0)) + elapsed
                item["lastLatency"] = elapsed
                item["lastError"] = ""
            else:
                item["failure"] += 1
                item["lastError"] = error[:200]
            item["lastSeen"] = int(time.time())
            self.metrics[name] = item
            should_save = time.time() - self._last_metrics_save > 5
            if should_save:
                self._last_metrics_save = time.time()
        if should_save:
            self._save_metrics()

    def _save_metrics(self) -> None:
        try:
            self.metrics_file.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.metrics_file.with_suffix(".tmp")
            with self.lock:
                snapshot = dict(self.metrics)
            tmp.write_text(json.dumps(snapshot, ensure_ascii=False), encoding="utf-8")
            tmp.replace(self.metrics_file)
        except Exception as exc:
            log("METRICS 保存失败:", repr(exc))

    def reset_metrics(self) -> None:
        """清空按源统计，并让所有源重新走冷启动超时（避免一次网络抖动把源永久降级）。"""
        with self.lock:
            self.metrics = {}
            self._last_metrics_save = 0.0
        self._loaded_apis.clear()
        try:
            self.metrics_file.unlink(missing_ok=True)
        except Exception:
            pass

    def metrics_payload(self) -> dict:
        with self.lock:
            snapshot = dict(self.metrics)
        for item in snapshot.values():
            successes = max(1, int(item.get("success", 0)))
            item["avgLatency"] = round(float(item.get("totalLatency", 0)) / successes, 2)
        return {"sources": snapshot, "count": len(snapshot)}

    def health(self) -> tuple[int, dict]:
        java = self.host.snapshot()
        ok = bool(java.get("alive"))
        with REQUEST_STATS_LOCK:
            stats = dict(REQUEST_STATS)
        return (200 if ok else 503), {
            "ok": ok,
            "service": "yingmu-bridge",
            "version": BRIDGE_VERSION,
            "warming": not WARM_READY.is_set(),
            "java": ok,
            "javaDetail": java,
            "queue": stats,
        }

    def record_source(self, query: dict[str, str]) -> None:
        """记住最近用过的 JAR 源，桥接重启时用它预热 JavaHost。"""
        spider = (query.get("spider") or query.get("jar") or "").strip()
        api = (query.get("api") or "").strip()
        if not spider or not api.startswith("csp_"):
            return
        entry = {
            "spider": spider,
            "api": api,
            "key": (query.get("key") or "").strip(),
            "ext": (query.get("ext") or "").strip(),
        }
        with self.lock:
            try:
                data = json.loads(self.sources_file.read_text(encoding="utf-8"))
                if not isinstance(data, dict):
                    data = {}
            except Exception:
                data = {}
            data[stable_hash(spider)[:16]] = entry
            items = list(data.items())[-6:]
            now = time.time()
            if now - self._last_source_save < 5:
                return
            self._last_source_save = now
            try:
                self.sources_file.parent.mkdir(parents=True, exist_ok=True)
                tmp = self.sources_file.with_suffix(".tmp")
                tmp.write_text(json.dumps(dict(items), ensure_ascii=False), encoding="utf-8")
                tmp.replace(self.sources_file)
            except Exception as exc:
                log("WARM 保存源失败:", repr(exc))

    def warm_async(self) -> bool:
        """按需预热：立刻返回，后台加载最近用过的 JAR。"""
        with self._warm_lock:
            if self._warming:
                return False
            self._warming = True
        threading.Thread(target=self._warm_worker, name="warm-ondemand", daemon=True).start()
        return True

    def _warm_worker(self) -> None:
        try:
            self.warm()
        finally:
            with self._warm_lock:
                self._warming = False

    def _wait_idle(self, seconds: float = 20.0) -> bool:
        """预热让位给正在进行的搜索，避免抢掉 5 个槽位里的一个。"""
        deadline = time.time() + seconds
        while time.time() < deadline:
            with REQUEST_STATS_LOCK:
                if REQUEST_STATS["active"] == 0:
                    return True
            time.sleep(0.2)
        return False

    def warm(self) -> None:
        """启动后在后台加载一次最近用过的 JAR，避免用户第一次搜索撞上冷启动。"""
        try:
            data = json.loads(self.sources_file.read_text(encoding="utf-8"))
        except Exception:
            return
        if not isinstance(data, dict):
            return
        # 只预热最近 2 个源，避免启动时等太久。
        for entry in list(data.values())[-2:]:
            if not isinstance(entry, dict):
                continue
            if not self._wait_idle():
                log("WARM 跳过（搜索进行中）:", entry.get("key") or entry.get("api"))
                continue
            try:
                log("WARM 预热:", entry.get("key") or entry.get("api"))
                payload = self._input(dict(entry))
                with REQUEST_SEMAPHORE:
                    raw = self.host.request(payload, timeout=60)
                log("WARM 首页完成:", str(raw)[:80])
                # 再跑一次搜索，把 site session / 域名探测也预热掉。
                search_payload = self._input({**entry, "wd": "测试", "pg": "1"})
                search_payload["deadline"] = 60
                with REQUEST_SEMAPHORE:
                    raw = self.host.request(search_payload, timeout=60)
                log("WARM 搜索完成:", str(raw)[:80])
                if "error" not in raw:
                    with self.lock:
                        self._loaded_apis.add((entry.get("api") or "").strip())
            except Exception as exc:
                log("WARM 失败:", repr(exc))
        WARM_READY.set()

    def _input(self, query: dict[str, str]) -> dict:
        api = (query.get("api") or "").strip()
        key = (query.get("key") or query.get("siteKey") or "").strip()
        if not api.startswith("csp_"):
            raise ValueError(f"不支持的 api: {api}")
        jar_path = self.jars.resolve(query.get("spider") or query.get("jar") or "")
        jar_hash = stable_hash(str(jar_path))
        session_key = f"{key}|{api}|{(query.get('ext') or '')[:200]}"
        session_id = stable_hash(session_key)[:32]
        runtime_dir = CACHE_ROOT / "runtimes" / jar_hash
        site_dir = CACHE_ROOT / "sites" / sanitize(key)
        runtime_dir.mkdir(parents=True, exist_ok=True)
        site_dir.mkdir(parents=True, exist_ok=True)

        params: dict[str, object] = {}
        if query.get("play"):
            detail_id = ""
            with self.lock:
                detail_id = self.detail_ids.get(session_id, "")
            params = {
                "play": query.get("play"),
                "flag": query.get("flag", ""),
            }
            if detail_id:
                params["detailID"] = detail_id
        elif query.get("ids"):
            params = {"ids": query.get("ids")}
            with self.lock:
                self.detail_ids[session_id] = query.get("ids", "")
        elif query.get("wd"):
            params = {"wd": query.get("wd"), "pg": query.get("pg", "1")}
        elif query.get("t"):
            params = {"t": query.get("t"), "pg": query.get("pg", "1")}
        else:
            params = {}

        return {
            "runtime": jar_hash,
            "runtimeCache": str(runtime_dir),
            "jar": str(jar_path),
            "session": session_id,
            "cache": str(site_dir),
            "key": key,
            "api": api,
            "ext": query.get("ext") or "",
            "deadline": 8 if query.get("wd") else 150,
            "params": params,
        }

    def handle(self, query: dict[str, str], public_base: str) -> tuple[int, dict]:
        started = time.time()
        payload = self._input(query)
        self.record_source(query)
        api = (query.get("api") or "").strip()
        # 已经跑过的源：搜索 8 秒就放弃；从没加载过的源首次要解密 dex、起 native guard，
        # 8 秒必然超时，所以冷启动放宽到 20 秒。详情/播放固定 120 秒。
        if query.get("wd"):
            with self.lock:
                cold = api not in self._loaded_apis
                average = self._api_latency.get(api, 0.0)
            if cold or average <= 0:
                # 冷启动要解密 dex、起 native guard，给足时间。
                timeout = 20.0
            else:
                # 按这台机器的实际速度放宽：Mac 上常见的 2 秒源仍按 8 秒放弃，
                # Linux/盒子上 13 秒的慢源会自动拿到 20 秒，不会一刀切误杀。
                timeout = max(8.0, min(20.0, average * 3.0))
        else:
            timeout = 120.0
        payload["deadline"] = int(timeout)
        try:
            raw = self.host.request(payload, timeout=timeout)
            elapsed = time.time() - started
            if "error" not in raw:
                with self.lock:
                    self._loaded_apis.add(api)
                    if query.get("wd"):
                        previous = self._api_latency.get(api, 0.0)
                        self._api_latency[api] = elapsed if previous <= 0 else previous * 0.7 + elapsed * 0.3
            if "error" in raw:
                error = str(raw.get("error") or "插件请求失败")
                self.record_metric(query, False, time.time() - started, error)
                return 502, {"error": error}
            result = raw.get("result")
            if result is None:
                self.record_metric(query, True, time.time() - started)
                return 200, {}
            if isinstance(result, str):
                result = result.strip()
                if not result:
                    self.record_metric(query, True, time.time() - started)
                    return 200, {}
                try:
                    result = json.loads(result)
                except json.JSONDecodeError:
                    error = f"插件返回非 JSON: {result[:200]}"
                    self.record_metric(query, False, time.time() - started, error)
                    return 502, {"error": error}
            self.record_metric(query, True, time.time() - started)
            return 200, rewrite_local_proxy(result, public_base, self.token)
        except Exception as exc:
            self.record_metric(query, False, time.time() - started, str(exc))
            raise


def rewrite_local_proxy(value, public_base: str, token: str = ""):
    """把插件返回的 127.0.0.1:9978 本地代理地址改成局域网可访问的 /upstream 地址。"""
    if isinstance(value, dict):
        return {k: rewrite_local_proxy(v, public_base, token) for k, v in value.items()}
    if isinstance(value, list):
        return [rewrite_local_proxy(v, public_base, token) for v in value]
    if isinstance(value, str):
        for prefix in ("http://127.0.0.1:9978", "http://localhost:9978"):
            if value.startswith(prefix):
                url = public_base + "/upstream" + value[len(prefix):]
                if token:
                    url += ("&" if "?" in url else "?") + "token=" + urllib.parse.quote(token)
                return url
    return value


BRIDGE: Bridge | None = None
TOKEN = ""
WARM_READY = threading.Event()
CONCURRENCY = max(1, int(os.environ.get("YINGMU_BRIDGE_CONCURRENCY", "5")))
REQUEST_SEMAPHORE = threading.Semaphore(CONCURRENCY)


class BridgeHTTPServer(ThreadingHTTPServer):
    # Python's default listen backlog is 5. 影幕搜索会并发几十个源，
    # backlog 太小会导致 connection reset / broken pipe，表现为一直转圈。
    request_queue_size = 256
    daemon_threads = True
    allow_reuse_address = True


class Handler(BaseHTTPRequestHandler):
    server_version = "YingMuBridge/1.1"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        log("%s %s" % (self.address_string(), fmt % args))

    def _authorized(self, query: dict[str, str] | None = None) -> bool:
        if not TOKEN:
            return True
        header = self.headers.get("Authorization", "")
        if header == f"Bearer {TOKEN}":
            return True
        if query and query.get("token") == TOKEN:
            return True
        return False

    def _write(self, status: int, payload: dict):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        query = dict(urllib.parse.parse_qsl(parsed.query, keep_blank_values=True))

        if parsed.path == "/health":
            status, payload = BRIDGE.health()  # type: ignore[union-attr]
            self._write(status, payload)
            return

        if parsed.path == "/warm":
            if not self._authorized(query):
                self._write(401, {"error": "unauthorized"})
                return
            started = BRIDGE.warm_async()  # type: ignore[union-attr]
            self._write(200, {"ok": True, "warming": started})
            return

        if parsed.path == "/metrics":
            if not self._authorized(query):
                self._write(401, {"error": "unauthorized"})
                return
            self._write(200, BRIDGE.metrics_payload())  # type: ignore[union-attr]
            return

        if parsed.path.startswith("/upstream"):
            if not self._authorized(query):
                self._write(401, {"error": "unauthorized"})
                return
            self._proxy_upstream(parsed)
            return

        if parsed.path != "/t4":
            self._write(404, {"error": "not found"})
            return
        if not self._authorized(query):
            log("AUTH 401", self.address_string(), query.get("api") or query.get("key") or "")
            self._write(401, {"error": "unauthorized"})
            return

        public_base = public_base_from(self.headers, self.server.server_port)
        cache_key = ResponseCache.key(query, public_base)
        leader, event, cached = BRIDGE.cache.begin(cache_key)  # type: ignore[union-attr]
        if cached is not None:
            self._write(cached[0], cached[1])
            return
        if not leader:
            with REQUEST_STATS_LOCK:
                REQUEST_STATS["waiting"] += 1
            try:
                event.wait(timeout=15)  # type: ignore[union-attr]
            finally:
                with REQUEST_STATS_LOCK:
                    REQUEST_STATS["waiting"] = max(0, REQUEST_STATS["waiting"] - 1)
            cached = BRIDGE.cache.get(cache_key)  # type: ignore[union-attr]
            if cached is not None:
                self._write(cached[0], cached[1])
            else:
                self._write(504, {"error": "相同请求仍在执行，请稍后重试"})
            return

        status = 502
        payload = {"error": "unknown"}
        try:
            with REQUEST_STATS_LOCK:
                REQUEST_STATS["waiting"] += 1
            with REQUEST_SEMAPHORE:
                with REQUEST_STATS_LOCK:
                    REQUEST_STATS["waiting"] = max(0, REQUEST_STATS["waiting"] - 1)
                    REQUEST_STATS["active"] += 1
                try:
                    status, payload = BRIDGE.handle(query, public_base)  # type: ignore[union-attr]
                finally:
                    with REQUEST_STATS_LOCK:
                        REQUEST_STATS["active"] = max(0, REQUEST_STATS["active"] - 1)
            BRIDGE.cache.finish(cache_key, status, payload, ResponseCache.ttl(query))  # type: ignore[union-attr]
            with REQUEST_STATS_LOCK:
                if 200 <= status < 300:
                    REQUEST_STATS["completed"] += 1
                else:
                    REQUEST_STATS["failed"] += 1
            self._write(status, payload)
        except Exception as exc:
            log("ERROR", repr(exc))
            payload = {"error": str(exc)}
            BRIDGE.cache.finish(cache_key, 502, payload, 30)  # type: ignore[union-attr]
            with REQUEST_STATS_LOCK:
                REQUEST_STATS["failed"] += 1
            self._write(502, payload)

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        query = dict(urllib.parse.parse_qsl(parsed.query, keep_blank_values=True))
        if parsed.path == "/metrics/reset":
            if not self._authorized(query):
                self._write(401, {"error": "unauthorized"})
                return
            BRIDGE.reset_metrics()  # type: ignore[union-attr]
            self._write(200, {"ok": True})
            return
        if parsed.path != "/batch":
            self._write(404, {"error": "not found"})
            return
        if not self._authorized(query):
            self._write(401, {"error": "unauthorized"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > 2 * 1024 * 1024:
                raise ValueError("请求体为空或过大")
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            wd = str(body.get("wd") or "").strip()
            sources = body.get("sources") or []
            if not wd:
                raise ValueError("缺少 wd")
            if not isinstance(sources, list):
                raise ValueError("sources 必须是数组")
            sources = [s for s in sources if isinstance(s, dict)][:32]
            if not sources:
                raise ValueError("sources 为空")
        except Exception as exc:
            self._write(400, {"error": str(exc)})
            return

        public_base = public_base_from(self.headers, self.server.server_port)

        def run_one(source: dict) -> dict:
            item = dict(query)
            item.update({str(k): str(v) for k, v in source.items() if v is not None})
            item["wd"] = wd
            item.setdefault("pg", "1")
            started = time.time()
            try:
                with REQUEST_SEMAPHORE:
                    status, payload = BRIDGE.handle(item, public_base)  # type: ignore[union-attr]
                return {
                    "key": item.get("key") or item.get("api") or "",
                    "status": status,
                    "payload": payload,
                    "elapsed": round(time.time() - started, 2),
                }
            except Exception as exc:
                return {
                    "key": item.get("key") or item.get("api") or "",
                    "status": 502,
                    "error": str(exc),
                    "elapsed": round(time.time() - started, 2),
                }

        with concurrent.futures.ThreadPoolExecutor(max_workers=CONCURRENCY) as pool:
            results = list(pool.map(run_one, sources))
        self._write(200, {"results": results})

    def _proxy_upstream(self, parsed):
        """流式转发到 JavaHost 的 127.0.0.1:9978 本地代理（网盘/HLS 代理用）。"""
        query = dict(urllib.parse.parse_qsl(parsed.query, keep_blank_values=True))
        query.pop("token", None)
        path = parsed.path[len("/upstream"):]
        if not path.startswith("/"):
            path = "/" + path
        if query:
            path += "?" + urllib.parse.urlencode(query)
        conn = None
        try:
            conn = http.client.HTTPConnection("127.0.0.1", 9978, timeout=180)
            headers = {}
            for key in ("Range", "User-Agent", "Referer", "Cookie", "Accept", "Accept-Encoding"):
                value = self.headers.get(key)
                if value:
                    headers[key] = value
            conn.request("GET", path, headers=headers)
            response = conn.getresponse()
            self.send_response(response.status)
            content_length = response.getheader("Content-Length")
            for key, value in response.getheaders():
                if key.lower() in ("transfer-encoding", "connection", "keep-alive", "content-length"):
                    continue
                self.send_header(key, value)
            if content_length:
                self.send_header("Content-Length", content_length)
            else:
                self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.close_connection = True
            self.end_headers()
            while True:
                chunk = response.read(64 * 1024)
                if not chunk:
                    break
                if content_length:
                    self.wfile.write(chunk)
                else:
                    self.wfile.write(f"{len(chunk):X}\r\n".encode("ascii") + chunk + b"\r\n")
                self.wfile.flush()
            if not content_length:
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            log("UPSTREAM ERROR", repr(exc))
            try:
                self._write(502, {"error": str(exc)})
            except Exception:
                pass
        finally:
            if conn:
                conn.close()


def watchdog(host: JavaHost) -> None:
    while True:
        time.sleep(5)
        if not host.is_alive():
            log("WATCHDOG JavaHost 已退出，桥接进程退出等待 systemd/launchd 重启")
            os._exit(1)
        if host.consecutive_timeouts >= 5:
            log("WATCHDOG JavaHost 连续超时，重启桥接进程")
            try:
                host.proc.kill()
            except Exception:
                pass
            os._exit(1)


def main():
    global BRIDGE, TOKEN
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=9980)
    parser.add_argument("--token", default=os.environ.get("YINGMU_BRIDGE_TOKEN", ""))
    args = parser.parse_args()
    TOKEN = args.token.strip()
    log("启动 JavaHost …")
    host = JavaHost()
    BRIDGE = Bridge(host, TOKEN)
    threading.Thread(target=BRIDGE.warm, name="warmup", daemon=True).start()
    threading.Thread(target=watchdog, args=(host,), name="watchdog", daemon=True).start()
    server = BridgeHTTPServer((args.host, args.port), Handler)
    log(f"影幕桥接已启动: http://{args.host}:{args.port}/t4")
    log("健康检查: http://<Mac 局域网 IP>:%d/health" % args.port)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        host.close()


if __name__ == "__main__":
    main()
