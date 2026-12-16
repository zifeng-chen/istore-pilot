"""agent 在线更新 —— 查 GitHub Release 最新版，下载 `.run` 自更新，失败自动回滚。

载体用 `.run`：它自己判断 opkg/apk（iStoreOS 24.10 用 opkg、25.12 用 apk），
一份文件两代系统通吃；`.ipk` 在 25.12 上会 `opkg: not found`。

下载源：GitHub Release 的固定别名 `istore-agent-<arch>.run` + 一组加速镜像前缀。
GitHub 国内直连常不通，所以每个 URL 先走镜像、最后直连兜底，第一个成功且大小对得上就用。

更新流程（apply 起后台线程）：
    下载 → 备份 /usr/lib/istore-agent → 写 updater.sh 后台执行 →
    updater.sh 里 `sh xxx.run` 覆盖安装 → 重启服务 → 读 VERSION 验证 → 不对就回滚。

config.json 和 data/ 都不在 /usr/lib/istore-agent 里，`.run` 覆盖安装不会动它们，
所以只备份代码目录。
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import threading
import time
import urllib.request

REPO = "zifeng-chen/istore-pilot"
API_LATEST = "https://api.github.com/repos/%s/releases/latest" % REPO
DL_BASE = "https://github.com/%s/releases/download" % REPO

MIRRORS = [
    "https://ghfast.top/",
    "https://gh-proxy.com/",
    "https://mirror.ghproxy.com/",
]

STATE = "/etc/istore-agent/data/update.json"
AGENT_DIR = "/usr/lib/istore-agent"
VERSION_FILE = os.path.join(AGENT_DIR, "VERSION")
RUN_TMP = "/tmp/istore-agent-update.run"
UPDATER = "/tmp/istore-agent-updater.sh"
BAK = AGENT_DIR + ".bak-update"

_UA = "istore-agent-updater/1.0"
_lock = threading.Lock()
_running = False

_ARCH = {
    "x86_64": "istore-agent-x86_64.run",
    "aarch64": "istore-agent-arm64.run",
    "armv7l": "istore-agent-armv7.run",
}


def current() -> str:
    try:
        v = open(VERSION_FILE, encoding="utf-8").read().strip()
        if v:
            return v
    except OSError:
        pass
    from . import server  # 延迟导入，避免循环
    return server.VERSION


def _ver_gt(a: str, b: str) -> bool:
    """a 是否比 b 新（按三段数值比，不是字符串比）。

    之前用 `latest != cur` 判断「有新版本」，本地领先远程时（比如本地升了
    0.4.8 而远程还 0.4.7）会误报可更新。必须比大小：只有 latest > current 才算。
    """
    def parts(v: str):
        return tuple(int(x) for x in re.sub(r"[-+].*", "", v).split(".") if x.isdigit())
    return parts(a) > parts(b)


def _http_get(url: str, timeout: float = 20.0) -> tuple:
    req = urllib.request.Request(url, headers={"User-Agent": _UA})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except Exception:
        return 0, b""


def _candidates(url: str) -> list:
    out = [m + url for m in MIRRORS]
    out.append(url)
    return out


def _arch_asset() -> str:
    try:
        m = subprocess.run(["uname", "-m"], capture_output=True, text=True,
                           timeout=3).stdout.strip()
        return _ARCH.get(m, "istore-agent-universal.run")
    except Exception:
        return "istore-agent-universal.run"


def _latest_info() -> dict:
    for url in _candidates(API_LATEST):
        status, body = _http_get(url, timeout=15.0)
        if status != 200 or not body:
            continue
        try:
            data = json.loads(body.decode("utf-8", "replace"))
        except ValueError:
            continue
        tag = str(data.get("tag_name") or "").lstrip("vV")
        assets = data.get("assets") or []
        sizes = {str(a.get("name")): int(a.get("size") or 0) for a in assets}
        if tag:
            return {"latest": tag, "sizes": sizes,
                    "notes": str(data.get("body") or "")[:400]}
    return {}


def check() -> dict:
    cur = current()
    info = _latest_info()
    latest = info.get("latest", "")
    has = bool(latest) and _ver_gt(latest, cur)
    return {"ok": True, "current": cur, "latest": latest or cur,
            "has_update": has, "notes": info.get("notes", "")}


def _save(payload: dict) -> None:
    payload.setdefault("ts", int(time.time()))
    try:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        with open(STATE, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False)
    except OSError:
        pass


def status() -> dict:
    try:
        with open(STATE, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {"phase": "idle", "ok": None}


def _download(asset: str, size: int) -> bool:
    url = "%s/%s" % (DL_BASE, asset)
    for cand in _candidates(url):
        status, body = _http_get(cand, timeout=120.0)
        if status != 200 or not body:
            continue
        if size and abs(len(body) - size) > 1024:
            continue
        try:
            with open(RUN_TMP, "wb") as fh:
                fh.write(body)
            return True
        except OSError:
            return False
    return False


def _write_updater(latest: str) -> None:
    lines = [
        "#!/bin/sh",
        "# 由 agent update 生成：覆盖安装 -> 重启 -> 验证 -> 失败回滚",
        "set -u",
        'NEW="%s"' % latest,
        'STATE="%s"' % STATE,
        'BAK="%s"' % BAK,
        'RUN="%s"' % RUN_TMP,
        'AGENT="%s"' % AGENT_DIR,
        'VF="%s"' % VERSION_FILE,
        'LOG="/tmp/istore-agent-update.log"',
        "",
        'wstate() { printf \'{"phase":"%s","latest":"%s","ok":null,"ts":%s}\\n\' "$1" "$NEW" "$(date +%s)" > "$STATE"; }',
        "",
        "wstate installing",
        'sh "$RUN" --check >/dev/null 2>&1 || true',
        'sh "$RUN" >> "$LOG" 2>&1',
        "",
        '/etc/init.d/istore-agent restart >> "$LOG" 2>&1',
        "sleep 6",
        "",
        'V=$(cat "$VF" 2>/dev/null)',
        'if [ "$V" = "$NEW" ]; then',
        '  printf \'{"phase":"done","current":"%s","latest":"%s","ok":true,"ts":%s}\\n\' "$V" "$NEW" "$(date +%s)" > "$STATE"',
        '  rm -f "$RUN"; rm -rf "$BAK" 2>/dev/null',
        "else",
        '  rm -rf "$AGENT"',
        '  mv "$BAK" "$AGENT" 2>/dev/null',
        '  /etc/init.d/istore-agent restart >> "$LOG" 2>&1',
        '  printf \'{"phase":"rolled_back","latest":"%s","ok":false,"error":"版本校验失败，已回滚","ts":%s}\\n\' "$NEW" "$(date +%s)" > "$STATE"',
        "fi",
    ]
    with open(UPDATER, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    os.chmod(UPDATER, 0o755)


def _apply_worker(latest: str, sizes: dict) -> None:
    global _running
    asset = _arch_asset()
    size = sizes.get(asset, 0)
    _save({"phase": "downloading", "current": current(), "latest": latest, "ok": None})
    if not _download(asset, size):
        _save({"phase": "failed", "latest": latest, "ok": False,
               "error": "下载失败（镜像与直连都试过）"})
        _running = False
        return
    _save({"phase": "backing_up", "latest": latest, "ok": None})
    try:
        if os.path.isdir(BAK):
            shutil.rmtree(BAK, ignore_errors=True)
        shutil.copytree(AGENT_DIR, BAK)
    except OSError as exc:
        _save({"phase": "failed", "latest": latest, "ok": False,
               "error": "备份失败：%s" % exc})
        _running = False
        return
    _save({"phase": "installing", "latest": latest, "ok": None})
    _write_updater(latest)
    subprocess.Popen(["sh", UPDATER], stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL)
    _running = False


LATEST_JSON = "/etc/istore-agent/data/latest.json"
_bg_started = False
_BG_INTERVAL = 6 * 3600


def _bg_once() -> None:
    """查一次最新版并写 latest.json（LuCI 状态页读它显示「可更新」徽标）。"""
    try:
        info = _latest_info()
        latest = info.get("latest", "")
        payload = {"current": current(), "latest": latest or current(),
                   "has_update": bool(latest) and _ver_gt(latest, current()),
                   "notes": info.get("notes", ""), "ts": int(time.time())}
        os.makedirs(os.path.dirname(LATEST_JSON), exist_ok=True)
        with open(LATEST_JSON, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False)
    except Exception:
        pass


def _bg_loop() -> None:
    while True:
        _bg_once()
        time.sleep(_BG_INTERVAL)


def start_background() -> None:
    """起后台检查线程（重复调用安全）。启动查一次 + 每 6 小时。"""
    global _bg_started
    if _bg_started:
        return
    _bg_started = True
    threading.Thread(target=_bg_loop, name="istore-agent-update-bg",
                     daemon=True).start()


def apply() -> dict:
    """发起一次更新（异步，App 用）：立即返回，下载/备份在后台线程。"""
    global _running
    with _lock:
        if _running:
            return {"ok": False, "error": "更新已在进行中"}
        _running = True
    info = _latest_info()
    latest = info.get("latest", "")
    if not latest or not _ver_gt(latest, current()):
        _running = False
        return {"ok": False, "error": "没有可更新的版本"}
    threading.Thread(target=_apply_worker, args=(latest, info.get("sizes", {})),
                     name="istore-agent-update", daemon=True).start()
    return {"ok": True, "latest": latest, "current": current()}


def apply_sync() -> dict:
    """同步版，给 LuCI 命令行用（`python3 -c 'update.apply_sync()'`）。

    阻塞到「下载 + 备份 + 启动 updater.sh」完成才返回 —— updater.sh 是独立进程，
    之后的安装/重启/验证不依赖本进程，Python 退出也不会中断它。
    """
    global _running
    with _lock:
        if _running:
            return {"ok": False, "error": "更新已在进行中"}
        _running = True
    info = _latest_info()
    latest = info.get("latest", "")
    if not latest or not _ver_gt(latest, current()):
        _running = False
        return {"ok": False, "error": "没有可更新的版本"}
    _apply_worker(latest, info.get("sizes", {}))
    return {"ok": True, "latest": latest, "current": current()}
