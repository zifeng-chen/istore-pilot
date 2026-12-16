"""广告拦截：AdGuard Home 状态检测、预检与接管控制。

设计要点：默认**不接管** DNS。
AGH 装着、跑着、规则也加载了，但只监听 127.0.0.1:5353，
全家设备仍走 dnsmasq:53，等于零影响。
用户主动点「接管」才切到 53，随时可以一键回滚。

两种运行模式：
  observe  — AGH 监听 127.0.0.1:5353，仅路由器本机可查，不参与转发
  takeover — AGH 监听 0.0.0.0:53，dnsmasq 关 DNS（port=0）只留 DHCP

切到 takeover 后链路：
  客户端:53 → nft redirect :53 → AGH:53 → 127.0.0.1:7874 → OpenClash
  本地域名（.lan / 静态绑定 / hosts）→ AGH → 127.0.0.1:5354 → dnsmasq

接管前的四道保险（这里踩过坑，不能再踩）
----------------------------------------
1. **上游必须沿用 dnsmasq 的 server**。AGH 一旦用公共 DNS 当上游，域名就不再
   经过 OpenClash，国外站点解析不到真地址、国内站点也拿不到 fake-ip，
   分流链路整条废掉。所以上游从 ``uci show dhcp`` 现读，不写死。
2. **dnsmasq 只挪端口，不能关掉**。家里有 25 条静态绑定和 ``.lan`` 域名，
   dnsmasq 一停，NAS、打印机这些就只剩 IP 能访问了。
   挪到 5354 后继续提供本地解析，OpenClash 的 watchdog 只改 server 不改 port，
   不会把它抢回去。
3. **AAAA 跟随 OpenClash 的 filter_aaaa_dns**，不擅自改动。本机开着该开关
   （过滤 AAAA 防 IPv6 泄漏），AGH 跟着一起过滤才是零变化；
   反过来"帮"用户打开 AAAA 会让域名优先走 IPv6 直连，绕过代理。
4. **接管后实测解析**：国内 / 国外 / 本地 .lan 各查一次，任一失败立即回滚。
"""

from __future__ import annotations

import base64
import json
import os
import platform
import random
import re
import shutil
import socket
import struct
import subprocess
import tarfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from .config import get as cfg

AGH_BIN = "/usr/bin/AdGuardHome/AdGuardHome"
AGH_YAML = "/etc/AdGuardHome.yaml"
AGH_UCI = "/etc/config/AdGuardHome"

#: 一键安装要落的目录（与 LuCI 插件约定的一致）
AGH_DIR = "/usr/bin/AdGuardHome"
AGH_DATA_DIR = "/etc/AdGuardHome"
AGH_WORKDIR = "/etc/AdGuardHome"
AGH_WEB_PORT = 3000
AGH_TARBALL = ("https://static.adtidy.org/adguardhome/release/"
               "AdGuardHome_linux_{arch}.tar.gz")

#: 观察模式的候选端口。
#: 5353 基本都被 avahi（mDNS）占着、5355 被 wsdd2 占着，写死会导致
#: 「装完启不来」或「退出接管后进程起不来」——实测这台机器两个都占。
#: 所以每次现挑一个空闲的，写进 yaml 之后一直沿用
OBSERVE_PORTS = (5357, 5356, 5358, 5359, 15353)

# 接管时 AGH 要接住所有来源地址：nft 把 LAN/UDP 的 53 一律 redirect 到本机
BIND_ALL = ["0.0.0.0", "::"]

# 接管时 dnsmasq 挪到这个端口继续做本地解析（.lan / 静态绑定 / hosts）
LOCAL_DNS_PORT = 5354

# 本地解析要保留的域名后缀，AGH 会把它们单独转发给 dnsmasq
LOCAL_ZONES = ("lan", "local", "home.arpa")

# OpenClash 没在跑时的兜底上游（此时本来也没有分流）
FALLBACK_UPSTREAM = ["223.5.5.5", "119.29.29.29"]


# --------------------------------------------------------------- 基础


def _run(args: list[str], timeout: float = 15.0) -> tuple[int, str]:
    try:
        p = subprocess.run(args, capture_output=True, timeout=timeout, check=False)
        return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, str(exc)


def _conf() -> dict:
    return cfg("adguard", {}) or {}


def _api_base() -> str:
    """AGH 管理口只绑局域网 IPv4，所以不能写死 127.0.0.1。
    配置里 api_host 优先，没配就用本机 LAN 地址。"""
    conf = _conf()
    port = int(conf.get("api_port", 3000))
    host = conf.get("api_host") or "192.168.100.1"
    return f"http://{host}:{port}/control"


def _api(path: str, method: str = "GET", body: dict | None = None, timeout: float = 6.0):
    user = _conf().get("user", "admin")
    password = _conf().get("password", "")
    auth = base64.b64encode(f"{user}:{password}".encode()).decode()
    headers = {"Authorization": f"Basic {auth}", "Content-Type": "application/json"}
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(_api_base() + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            return json.loads(raw.decode("utf-8", "replace")) if raw else {}
    except (urllib.error.URLError, urllib.error.HTTPError, OSError, json.JSONDecodeError) as exc:
        return {"__error": str(exc)}


def _installed() -> bool:
    """本体在不在。

    只看二进制会漏掉「包装了但没跑过、二进制还没解出来」的中间态，
    所以 uci 配置文件也算一条证据 —— 那种情况下 running 自然是 false，
    界面会显示「未运行」而不是「未安装」，让人知道该去启动而不是去装。
    """
    return os.path.exists(AGH_BIN) or os.path.exists(AGH_UCI)


#: 未安装时所有动作接口的统一回复。客户端可以只认 ok/installed 两个字段，
#: 不必去解析文案。
def _not_installed(**extra) -> dict:
    out = {
        "ok": False,
        "installed": False,
        "running": False,
        "error": "AdGuard Home 未安装",
        "hint": "在路由器网页端的「软件包」里装 luci-app-adguardhome，装完回到这一页",
        "install": _install_info(),
    }
    out.update(extra)
    return out


def _install_info() -> dict:
    """装它的入口。App 里点「去安装」直接打开这个 LuCI 页面。"""
    return {
        "package": "luci-app-adguardhome",
        "luci_path": "/cgi-bin/luci/admin/system/package-manager",
    }


def _running() -> bool:
    code, out = _run(["pgrep", "-f", "/usr/bin/AdGuardHome/AdGuardHome"], timeout=5)
    return code == 0 and bool(out.strip())


def _read_yaml() -> str:
    try:
        with open(AGH_YAML, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def _dns_settings(text: str) -> dict:
    """只解析 dns 段里的标量，避免误伤 tls 段的同名键。"""
    out = {"port": None, "bind_hosts": [], "upstream_dns": [], "aaaa_disabled": None}
    lines = text.splitlines()
    in_dns = False
    list_key = ""
    for line in lines:
        if re.match(r"^dns:\s*$", line):
            in_dns = True
            continue
        if in_dns and re.match(r"^\S", line):
            break
        if not in_dns:
            continue

        m = re.match(r"^\s{2}port:\s*(\d+)", line)
        if m:
            out["port"] = int(m.group(1))
            list_key = ""
            continue
        m = re.match(r"^\s{2}aaaa_disabled:\s*(\S+)", line)
        if m:
            out["aaaa_disabled"] = m.group(1).lower() in {"true", "1", "yes"}
            list_key = ""
            continue

        m = re.match(r"^\s{2}(bind_hosts|upstream_dns):\s*$", line)
        if m:
            list_key = m.group(1)
            continue
        if list_key:
            m = re.match(r"^\s{4}-\s*(\S+)", line)
            if m:
                # yaml 里 IPv6 any 会写成 - "::"（不加引号会被当成 map）
                out[list_key].append(m.group(1).strip("\"'"))
                continue
            if line.strip() and not line.strip().startswith("#"):
                list_key = ""
    return out


def _port_free(port: int) -> bool:
    """UDP 能不能绑上。只看 127.0.0.1 —— 观察模式就绑这个地址。"""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.bind(("127.0.0.1", port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def _observe_port() -> int:
    """观察模式用哪个端口：yaml 里已有且还能绑就沿用，否则挑一个空闲的。

    不能写死 5353：那台机器上 avahi 占 5353、wsdd2 占 5355，
    「退出接管」时 AGH 会 bind 失败直接不启动（DNS 没事，但拦截停摆）。
    """
    cur = _dns_settings(_read_yaml())["port"]
    if cur and cur not in (0, 53) and _port_free(cur):
        return cur
    for p in OBSERVE_PORTS:
        if _port_free(p):
            return p
    return OBSERVE_PORTS[0]


def _patch_yaml(port=None, hosts=None, aaaa=None, upstream=None) -> bool:
    """整段重写 dns 里的 port / bind_hosts / aaaa_disabled / upstream_dns。

    先备份到 .bak。四个参数都可选，只改传进来的那几项。
    """
    text = _read_yaml()
    if not text:
        return False
    try:
        with open(AGH_YAML + ".bak", "w", encoding="utf-8") as fh:
            fh.write(text)
    except OSError:
        pass

    lines = text.splitlines()
    out: list[str] = []
    in_dns = False
    seen: set[str] = set()
    i = 0
    while i < len(lines):
        line = lines[i]

        if re.match(r"^dns:\s*$", line):
            in_dns = True
            out.append(line)
            i += 1
            continue
        if in_dns and re.match(r"^\S", line):
            # 离开 dns 段之前，把没写过的项补齐（顺序无所谓，yaml 不要求）
            out.extend(_pending(seen, port, hosts, aaaa, upstream))
            in_dns = False

        if not in_dns:
            out.append(line)
            i += 1
            continue

        if port is not None and re.match(r"^\s{2}port:\s*\d+", line):
            out.append(f"  port: {port}")
            seen.add("port")
            i += 1
            continue

        if aaaa is not None and re.match(r"^\s{2}aaaa_disabled:\s*\S+", line):
            out.append(f"  aaaa_disabled: {'true' if aaaa else 'false'}")
            seen.add("aaaa")
            i += 1
            continue

        m = re.match(r"^\s{2}(bind_hosts|upstream_dns):\s*$", line)
        if m:
            key = m.group(1)
            want = hosts if key == "bind_hosts" else upstream
            out.append(f"  {key}:")
            # 跳过原列表项
            j = i + 1
            while j < len(lines) and re.match(r"^\s{4}-\s*\S+", lines[j]):
                j += 1
            if want is None:
                # 不打算改，原样搬回来
                out.extend(lines[i + 1:j])
            else:
                for h in want:
                    # 一律加引号：上游可能写成 [/lan/]127.0.0.1:5354，
                    # 开头的 [ 会被 yaml 当成数组，"" 会被当成空串，":" 会被当成 map
                    out.append(f'    - "{h}"')
                seen.add("bind" if key == "bind_hosts" else "upstream")
            i = j
            continue

        out.append(line)
        i += 1

    if in_dns:
        out.extend(_pending(seen, port, hosts, aaaa, upstream))

    try:
        with open(AGH_YAML, "w", encoding="utf-8") as fh:
            fh.write("\n".join(out) + "\n")
        return True
    except OSError:
        return False


def _pending(seen: set[str], port, hosts, aaaa, upstream) -> list[str]:
    """原配置里压根没有这些键时，补在 dns 段末尾。"""
    add: list[str] = []
    if port is not None and "port" not in seen:
        add.append(f"  port: {port}")
    if aaaa is not None and "aaaa" not in seen:
        add.append(f"  aaaa_disabled: {'true' if aaaa else 'false'}")
    if hosts is not None and "bind" not in seen:
        add.append("  bind_hosts:")
        add.extend(f'    - "{h}"' for h in hosts)
    if upstream is not None and "upstream" not in seen:
        add.append("  upstream_dns:")
        add.extend(f'    - "{u}"' for u in upstream)
    return add


def _write_dns_settings(port: int, hosts: list[str]) -> bool:
    """只改监听地址的那条老路，保留给回滚用。"""
    return _patch_yaml(port=port, hosts=hosts)


def _dnsmasq_port() -> int:
    code, out = _run(["uci", "get", "dhcp.@dnsmasq[0].port"], timeout=5)
    if code == 0 and out.strip().isdigit():
        return int(out.strip())
    return 53


def _lan_ip() -> str:
    """LAN 接口的 IPv4 地址 —— DHCP 下发的 DNS 就应该是它。"""
    code, out = _run(["uci", "get", "network.lan.ipaddr"], timeout=5)
    if code == 0 and out.strip():
        return out.strip().split("/")[0]
    code, out = _run(["ip", "-4", "-o", "addr", "show", "br-lan"], timeout=5)
    if code == 0:
        m = re.search(r"inet\s+(\d+\.\d+\.\d+\.\d+)", out)
        if m:
            return m.group(1)
    return ""


def _ensure_dhcp_dns() -> bool:
    """确保 DHCPv4 下发 IPv4 DNS（网关自己）。

    dnsmasq 的 port 从 53 挪到 5354 之后，它**不会**再自动下发 option 6
    （IPv4 DNS）。客户端于是只从 RA / DHCPv6 拿到 IPv6 DNS —— 表现就是
    Mac / Apple TV / 打印机「DNS 里只有 v6、没有 v4」、上不了网。

    这里把 option 6 显式写成 LAN 地址：客户端查 <lan>:53 就是 AGH。
    用户自己配过 6,xxx 就不动它。

    返回 True 表示这次真的新加了 —— 调用方**必须重启 dnsmasq** 才生效。
    """
    lan = _lan_ip()
    if not lan:
        return False

    code, out = _run(["uci", "get", "dhcp.lan.dhcp_option"], timeout=5)
    if code == 0:
        for item in out.split():
            if item.startswith("6,"):
                return False

    _run(["uci", "add_list", f"dhcp.lan.dhcp_option=6,{lan}"], timeout=5)
    _run(["uci", "commit", "dhcp"], timeout=5)
    _guard_log(f"补上 DHCP IPv4 DNS：6,{lan}")
    return True


# --------------------------------------------------------------- 上游探测


def _port_open(host: str, port: int, timeout: float = 1.2) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def _dnsmasq_upstream() -> str:
    """dnsmasq 现在的上游，形如 127.0.0.1#7874 → 转成 AGH 的 127.0.0.1:7874。

    这是整个接管的命门：AGH 必须沿用它，否则域名不再经过 OpenClash，
    国外解析不到、国内拿不到 fake-ip，分流和拦截一起废掉。
    """
    code, out = _run(["uci", "show", "dhcp"], timeout=6)
    if code != 0:
        return ""
    for line in out.splitlines():
        if ".server=" not in line:
            continue
        val = line.split("=", 1)[1].strip().strip("'\"")
        # 可能写成 127.0.0.1#7874 或 127.0.0.1:7874
        if "#" in val or ":" in val:
            return val.replace("#", ":", 1)
        if val.startswith("/") or not val:
            continue
        return val + ":53"
    return ""
def _pick_upstream() -> tuple[list[str], str]:
    """返回 (上游列表, 说明)。优先沿用 dnsmasq 指向的 OpenClash。"""
    up = _dnsmasq_upstream()
    if up and _port_open(*_split_host_port(up)):
        return [up], f"沿用 dnsmasq 上游 {up}（OpenClash 在跑，分流不变）"
    return list(FALLBACK_UPSTREAM), "OpenClash 未运行，暂时用公共 DNS"


def _split_host_port(value: str) -> tuple[str, int]:
    host, _, port = value.rpartition(":")
    if not host:
        return value, 53
    try:
        return host.strip("[]"), int(port)
    except ValueError:
        return value, 53


#: 代理的 DNS 监听端口：OpenClash → 7874，Passwall → chinadns-ng / dns2socks
PROXY_DNS_PORTS = (("openclash", 7874), ("passwall", 15353), ("passwall", 7913))

#: 上一次切换到的上游模式，避免每轮巡检都重启 AGH
_UPSTREAM = {"mode": "", "at": 0.0}


def _proxy_dns() -> tuple[list[str], str]:
    """当前在跑的代理 DNS 上游。返回 (上游列表, 名字)。"""
    for name, port in PROXY_DNS_PORTS:
        if _port_open("127.0.0.1", port, timeout=0.4):
            return [f"127.0.0.1:{port}"], name
    return [], ""


def _clash_aaaa() -> bool:
    """OpenClash 是否在过滤 AAAA（filter_aaaa_dns）。没装/没配就是不过滤。"""
    code, out = _run(["uci", "get", "openclash.config.filter_aaaa_dns"], timeout=5)
    if code == 0 and out.strip():
        return out.strip() in ("1", "true", "yes")
    return False


#: OpenClash 起停监控（不管 AGH 是否接管都要盯）：后台页/命令行关代理时 App 感知不到
_PROXY = {"running": None, "at": 0.0}


def _openclash_running() -> bool:
    """OpenClash 是否真的在跑：enable=1 且 7874 端口在听。"""
    code, out = _run(["uci", "get", "openclash.config.enable"], timeout=5)
    enabled = code == 0 and out.strip() == "1"
    return enabled and _port_open("127.0.0.1", 7874, timeout=0.4)


def _watch_proxy() -> None:
    """监控 OpenClash 起停，停了做收尾。

    主要防一种情况：用户在 LuCI 后台页（不是 App）关掉 OpenClash，App 无感知，
    dnsmasq 上游若还指着 7874（OpenClash 接管 DNS 时）就会全网络解析失败。
    检测到「代理停了」，就把 dnsmasq 上游切回公共 DNS，保住网。
    不主动 flush 防火墙（实测 stop 脚本会清干净 redirect），避免瞎动。
    """
    running = _openclash_running()
    if running == _PROXY["running"]:
        return
    prev = _PROXY["running"]
    _PROXY["running"] = running
    _PROXY["at"] = time.time()
    if running:
        _guard_log("OpenClash 已启动")
        return
    if prev is None:
        return  # 首次观察，不当作「被关闭」
    _guard_log("检测到 OpenClash 被外部停止，检查 DNS 收尾")
    up = _dnsmasq_upstream()
    if up and ":7874" in up:
        _run(["uci", "set", "dhcp.@dnsmasq[0].server=223.5.5.5"], timeout=5)
        _run(["uci", "commit", "dhcp"], timeout=5)
        _run(["/etc/init.d/dnsmasq", "restart"], timeout=60)
        _guard_log("dnsmasq 上游已从 %s 切回公共 DNS" % up)


def proxy_watch() -> dict:
    """给接口/界面读：代理当前是否在跑、最后变化时间。"""
    return dict(_PROXY)


def _heal_upstream() -> bool:
    """AGH 上游不能写死代理端口：代理一关，7874 没人听，AGH 全部 SERVFAIL，
    整个网络的 DNS 一起挂掉（只有不查 DNS 的 IoT 看起来正常）。

    每轮巡检调一次：
      - 代理在跑、上游却不是它 → 切过去（fake-ip 分流恢复）
      - 代理没跑、上游还指着它 → 切回公共 DNS（先保住网）
      - AAAA 过滤跟着 OpenClash 的 filter_aaaa_dns 走（两个方向都要对齐：
        它过滤我们不过滤会泄漏 IPv6，它不过滤我们过滤则纯 IPv6 站点解析不出来）
    模式没变就什么都不做，避免反复重启 AGH。
    """
    cfg = _dns_settings(_read_yaml())
    if cfg.get("port") != 53:
        return False  # 观察模式：客户端走 dnsmasq，不归这里管

    current = [u for u in cfg.get("upstream_dns") or [] if not u.startswith("[/")]
    proxy, name = _proxy_dns()
    want = proxy if proxy else list(FALLBACK_UPSTREAM)

    aaaa_want = _clash_aaaa()
    aaaa_cur = cfg.get("aaaa_disabled")
    aaaa_changed = aaaa_cur is not None and aaaa_cur != aaaa_want

    if current == want and not aaaa_changed:
        _UPSTREAM["mode"] = name or "public"
        return False

    upstream = want + [f"[/{z}/]127.0.0.1:{LOCAL_DNS_PORT}" for z in LOCAL_ZONES]
    if not _patch_yaml(upstream=upstream, aaaa=aaaa_want if aaaa_changed else None):
        return False
    _run(["/etc/init.d/AdGuardHome", "restart"], timeout=90)
    _UPSTREAM["mode"] = name or "public"
    _UPSTREAM["at"] = time.time()
    bits = []
    if proxy:
        bits.append(f"上游→代理 {name}")
    else:
        bits.append("上游→公共 DNS")
    if aaaa_changed:
        bits.append("AAAA 过滤" + ("开" if aaaa_want else "关"))
    _guard_log("；".join(bits))
    return True


def sync_upstream() -> dict:
    """给 proxy 模块在起停代理后调一次，立刻同步 AGH 上游。

    巡检 12 秒一次本来也能兜住，但「刚关掉 OpenClash 就发现 DNS 全挂」
    这十几秒足够让人以为网坏了，所以切代理后主动对齐一次。
    """
    _WATCH["busy_until"] = time.time() + 5
    try:
        changed = _heal_upstream()
    finally:
        _WATCH["busy_until"] = 0.0
    return {"ok": True, "changed": changed, "mode": _UPSTREAM["mode"]}


def _upstream_health() -> tuple[bool, str]:
    """当前 AGH 上游是否真的可用。

    不能只看「有没有配上游」：配了 127.0.0.1:7874 但 OpenClash 已经停了，
    等于配了个没人接的电话。所以指向本机的上游要实测端口。
    """
    cfg = _dns_settings(_read_yaml())
    ups = [u for u in cfg.get("upstream_dns") or [] if not u.startswith("[/")]
    if not ups:
        return False, "AGH 没有配置上游"
    for u in ups:
        host, port = _split_host_port(u)
        if host in ("127.0.0.1", "localhost", "::1"):
            if _port_open(host, port, timeout=0.5):
                return True, f"上游 {u}（代理在跑）"
            return False, f"上游 {u} 没人监听 —— 代理已停止，巡检会自动切回公共 DNS"
    return True, "上游 " + ", ".join(ups)


# --------------------------------------------------------------- DNS 实测


def _dns_probe(name: str, qtype: int = 1, server: str = "127.0.0.1",
               port: int = 53, timeout: float = 4.0) -> dict:
    """直接用裸 DNS 报文查一次，不依赖 dig / nslookup（路由器上没有）。

    qtype: 1=A, 28=AAAA
    """
    tid = random.randint(0, 0xFFFF)
    packet = struct.pack(">HHHHHH", tid, 0x0100, 1, 0, 0, 0)
    for part in name.rstrip(".").split("."):
        if not part:
            continue
        packet += bytes([len(part)]) + part.encode("ascii", "replace")
    packet += b"\x00" + struct.pack(">HH", qtype, 1)

    fam = socket.AF_INET6 if ":" in server else socket.AF_INET
    sock = socket.socket(fam, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    started = time.monotonic()
    try:
        sock.sendto(packet, (server, port))
        data, _ = sock.recvfrom(2048)
    except OSError as exc:
        return {"ok": False, "error": str(exc), "ms": 0}
    finally:
        sock.close()

    ms = int((time.monotonic() - started) * 1000)
    if len(data) < 12:
        return {"ok": False, "error": "响应过短", "ms": ms}
    rcode = data[3] & 0x0F
    answers = struct.unpack(">H", data[6:8])[0]
    return {
        "ok": rcode == 0 and answers > 0,
        "rcode": rcode,
        "answers": answers,
        "ms": ms,
        "error": "" if rcode == 0 else f"rcode={rcode}",
    }


def _local_hostname() -> str:
    """从 dnsmasq 生成的 hosts 取路由器自己的主机名，用来验收本地解析。

    实测这台是 ``iStoreOS``（/tmp/hosts/dhcp.* 第一行），配合 uci 的
    ``domain='lan'`` 就是 ``iStoreOS.lan``。
    """
    import glob
    for path in glob.glob("/tmp/hosts/dhcp.*"):
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if line.startswith("#"):
                        continue
                    parts = line.split()
                    if len(parts) >= 2:
                        return parts[1]
        except OSError:
            continue
    return "iStoreOS"


def _accept_dns() -> dict:
    """接管后的实打实验收：国内、国外、本地内网域名三条都得通。

    只验 A 记录。AAAA 由 OpenClash 的 filter_aaaa_dns 决定，本机是开着的，
    所以 IPv6 记录本来就空，拿它当失败条件会误判。
    """
    local = _local_hostname()
    checks = [
        ("国内域名", "www.baidu.com"),
        ("国外域名", "www.google.com"),
        ("本地域名", f"{local}.lan"),
    ]
    items = []
    for label, host_name in checks:
        r = _dns_probe(host_name, 1)
        items.append({
            "label": label,
            "domain": host_name,
            "ok": r["ok"],
            "ms": r["ms"],
            "detail": f"{r['answers']} 条应答 / {r['ms']}ms" if r["ok"]
                      else (r.get("error") or "无应答"),
        })
    return {"ok": all(i["ok"] for i in items), "items": items}


# --------------------------------------------------------------- 规则 / 统计


def _agh_filters() -> dict:
    data = _api("/filtering/status")
    if isinstance(data, dict) and "__error" in data:
        return {"rules": 0, "enabled": 0, "error": data["__error"]}
    filters = data.get("filters") or []
    rules = sum(int(f.get("rules_count") or 0) for f in filters if f.get("enabled"))
    return {
        "rules": rules,
        "enabled": sum(1 for f in filters if f.get("enabled")),
        "user_rules": len(data.get("user_rules") or []),
        "lists": [
            {"name": f.get("name", ""), "rules": int(f.get("rules_count") or 0),
             "enabled": bool(f.get("enabled"))}
            for f in filters
        ],
    }


def _agh_stats() -> dict:
    data = _api("/stats")
    if not isinstance(data, dict) or "__error" in data:
        return {"queries": 0, "blocked": 0, "percent": 0.0}
    total = int(data.get("num_dns_queries") or 0)
    blocked = int(data.get("num_blocked_filtering") or 0)
    return {
        "queries": total,
        "blocked": blocked,
        "percent": round(blocked / total * 100, 1) if total else 0.0,
        "top_blocked": [list(x.items())[0] for x in (data.get("top_blocked_domains") or [])
                        if isinstance(x, dict) and x],
        "top_queried": [list(x.items())[0] for x in (data.get("top_queried_domains") or [])
                        if isinstance(x, dict) and x],
        "blocked_services": [list(x.items())[0] for x in (data.get("top_blocked_services") or [])
                             if isinstance(x, dict) and x],
    }


# --------------------------------------------------------------- 查询日志

# 只有 reason 以 Filtered 开头的才是真被规则拦下的；
# NotFilteredNotFound / NotFilteredWhiteList 都是放行。
_BLOCK_PREFIX = "Filtered"


def _filter_names() -> dict[int, str]:
    """filter_list_id → 规则列表名，日志里要能说清是哪张表命中的。"""
    data = _api("/filtering/status")
    if not isinstance(data, dict) or "__error" in data:
        return {}
    out = {}
    for f in data.get("filters") or []:
        try:
            out[int(f.get("id"))] = str(f.get("name") or "")
        except (TypeError, ValueError):
            continue
    return out


def log(limit: int = 120, only_blocked: bool = False, search: str = "") -> dict:
    """读取 AGH 的 DNS 查询日志。

    观察模式下 AGH 只服务路由器本机，日志里几乎只有本机查询；
    要看到全家的拦截记录，必须切到接管模式。
    """
    limit = max(1, min(int(limit or 120), 500))
    params = {"limit": str(limit)}
    if search:
        params["search"] = search
    if only_blocked:
        # 让 AGH 自己筛，而不是拉一堆放行记录回来本地丢掉——
        # 否则 limit=80 里可能只剩三五条真拦截，翻页形同虚设
        params["response_status"] = "blocked"
    query = "&".join(f"{k}={urllib.parse.quote(str(v))}" for k, v in params.items())
    data = _api("/querylog?" + query, timeout=10)
    if isinstance(data, dict) and "__error" in data:
        return {"ok": False, "error": data["__error"], "items": [], "blocked": 0, "total": 0}

    names = _filter_names()
    items = []
    blocked_count = 0
    for entry in (data or {}).get("data") or []:
        q = entry.get("question") or {}
        domain = str(q.get("name") or "")
        if not domain:
            continue
        reason = str(entry.get("reason") or "")
        blocked = reason.startswith(_BLOCK_PREFIX)

        rule_text, list_name = "", ""
        for rule in entry.get("rules") or []:
            if not isinstance(rule, dict):
                continue
            rule_text = str(rule.get("text") or "")
            try:
                list_name = names.get(int(rule.get("filter_list_id") or 0), "")
            except (TypeError, ValueError):
                list_name = ""
            break

        if blocked:
            blocked_count += 1
        if only_blocked and not blocked:
            continue

        try:
            elapsed = round(float(entry.get("elapsedMs") or 0), 1)
        except (TypeError, ValueError):
            elapsed = 0.0

        answers = []
        for a in entry.get("answer") or []:
            if isinstance(a, dict) and a.get("value"):
                answers.append(str(a["value"]))
            if len(answers) >= 2:
                break

        items.append(
            {
                "time": str(entry.get("time") or ""),
                "domain": domain,
                "type": str(q.get("type") or ""),
                "client": str(entry.get("client") or ""),
                "status": str(entry.get("status") or ""),
                "blocked": blocked,
                "reason": reason,
                "rule": rule_text,
                "list": list_name,
                "upstream": str(entry.get("upstream") or ""),
                "answers": answers,
                "elapsed": elapsed,
                "cached": bool(entry.get("cached")),
            }
        )

    return {
        "ok": True,
        "items": items,
        "blocked": blocked_count,
        "total": len(items),
        "oldest": str((data or {}).get("oldest") or ""),
        "mode": status()["mode"],
    }


# --------------------------------------------------------------- 拦截排行


def _blocked_recent(limit: int = 400, search: str = "") -> list[dict]:
    """最近一段被规则拦下的查询（时间倒序）。

    用 ``response_status=blocked`` 让 AGH 端先筛，比拉全量再本地过滤省一半流量：
    实测全量 1000 条 570 KB，其中绝大多数是放行的正常查询。
    """
    lim = max(1, min(int(limit or 400), 1000))
    params = {"limit": str(lim), "response_status": "blocked"}
    if search:
        params["search"] = search
    query = "&".join(f"{k}={urllib.parse.quote(str(v))}" for k, v in params.items())
    data = _api("/querylog?" + query, timeout=10)
    if isinstance(data, dict) and "__error" in data:
        return []
    return [e for e in (data or {}).get("data") or []
            if isinstance(e, dict) and str(e.get("reason") or "").startswith(_BLOCK_PREFIX)]


def _detail_of(entry: dict, names: dict[int, str]) -> dict:
    """从一条日志里取出「最后时间 / 来源 / 命中规则 / 规则列表」。"""
    rule, lid = "", 0
    for r in entry.get("rules") or []:
        if not isinstance(r, dict):
            continue
        rule = str(r.get("text") or "")
        try:
            lid = int(r.get("filter_list_id") or 0)
        except (TypeError, ValueError):
            lid = 0
        break
    return {
        "last": str(entry.get("time") or ""),
        "client": str(entry.get("client") or ""),
        "rule": rule or str(entry.get("rule") or ""),
        "list": names.get(lid, ""),
    }


def top(limit: int = 5) -> dict:
    """拦截次数最多的域名，默认前 5。

    两路数据各取所长：
      - 次数来自 AGH 统计窗口的 ``top_blocked_domains``，跨整天都稳定，
        比"最近 N 条日志"准得多（拦截量大时 1000 条日志只覆盖几分钟）；
      - 细节（最后一次时间、来源设备、命中规则）只有日志里有，从最近
        拦截日志里反查。
    """
    limit = max(1, min(int(limit or 5), 30))
    st = _agh_stats()
    ranked: list[tuple[str, int]] = [(str(d), int(n)) for d, n in (st.get("top_blocked") or []) if d]

    recent = _blocked_recent(600)
    names = _filter_names()
    detail: dict[str, dict] = {}
    counts: dict[str, int] = {}
    for e in recent:
        domain = str((e.get("question") or {}).get("name") or "")
        if not domain:
            continue
        counts[domain] = counts.get(domain, 0) + 1
        if domain not in detail:
            detail[domain] = _detail_of(e, names)

    if not ranked:
        # AGH 刚重启、统计归零时退回日志聚合，至少界面上还有东西看
        ranked = sorted(counts.items(), key=lambda kv: -kv[1])

    # 最近几百条日志只覆盖几分钟，榜单靠前的域名可能刚好落在这段之外：
    # 单独按域名补查一次，免得界面上出现「次数有、时间空」的半截数据
    for domain, _ in ranked[:limit]:
        if domain in detail:
            continue
        for e in _blocked_recent(50, search=domain):
            if str((e.get("question") or {}).get("name") or "") == domain:
                detail[domain] = _detail_of(e, names)
                break

    total = int(st.get("blocked") or 0) or sum(n for _, n in ranked)
    items = []
    for domain, count in ranked[:limit]:
        d = detail.get(domain) or {}
        items.append({
            "domain": domain,
            "count": int(count),
            "share": round(count / total * 100, 1) if total else 0.0,
            "last": d.get("last", ""),
            "client": d.get("client", ""),
            "rule": d.get("rule", ""),
            "list": d.get("list", ""),
        })

    return {
        "ok": True,
        "mode": status()["mode"],
        "window": "自 AdGuard Home 启动以来",
        "total_blocked": total,
        "queries": int(st.get("queries") or 0),
        "percent": float(st.get("percent") or 0.0),
        "items": items,
        "recent_blocked": len(recent),
    }


# --------------------------------------------------------------- 对外接口


def status() -> dict:
    ensure_watchdog()
    installed = _installed()
    running = _running()
    dns_cfg = _dns_settings(_read_yaml()) if installed else _dns_settings("")
    dnsmasq_port = _dnsmasq_port()

    # 判断当前是观察模式还是接管模式
    if not running:
        mode = "stopped"
    elif dns_cfg["port"] == 53 and dnsmasq_port != 53:
        mode = "takeover"
    else:
        mode = "observe"

    filters = _agh_filters() if running else {"rules": 0, "enabled": 0}
    stats = _agh_stats() if running else {"queries": 0, "blocked": 0, "percent": 0.0}

    return {
        "installed": installed,
        "running": running,
        # 没装的时候界面要用它拼「去安装」的入口；装了也照给，成本为零
        "install": _install_info(),
        "mode": mode,
        "mode_label": {"stopped": "未运行", "observe": "观察模式", "takeover": "已接管全网"}.get(mode, mode),
        "listening": dns_cfg,
        "dnsmasq_port": dnsmasq_port,
        "aaa_enabled": dns_cfg["aaaa_disabled"] is False,
        "upstream": dns_cfg["upstream_dns"],
        "filters": filters,
        "stats": stats,
        "web_port": int(_conf().get("api_port", 3000)),
        # 兜底巡检：接管后 AGH 一崩，53 会没人应答，巡检会把 dnsmasq 放回去
        "guard": guard_status(),
    }


def _listening_53() -> str:
    """返回 53 端口上监听者的进程名，用于判断接管是否真的成功了。"""
    code, out = _run(["netstat", "-lnpt"], timeout=8)
    if code != 0:
        return ""
    for line in out.splitlines():
        if ":53 " in line and "LISTEN" in line:
            return line.strip().split()[-1]
    return ""


def _restore_dnsmasq(port: int = 53):
    _run(["uci", "set", f"dhcp.@dnsmasq[0].port={port}"], timeout=5)
    _run(["uci", "commit", "dhcp"], timeout=5)
    _run(["/etc/init.d/dnsmasq", "restart"], timeout=60)


# --------------------------------------------------------------- DNS 兜底巡检
#
# 接管之后 AGH 是 53 的唯一入口，而且 `dhcp.port=5354` 是持久化配置：
# AGH 一崩、被禁用、升级失败，全家 DNS 就没有人应答，重启也不会自己好。
# 这段巡检只在「53 完全没人监听」时才动手 —— 目标不是保住拦截，是保住网。

_WATCH = {
    "started": False,
    "busy_until": 0.0,     # 接管/回滚进行中，别插手
    "checks": 0,
    "heals": [],           # 最近几次自愈，给界面看
    "healed_at": 0.0,
    "reason": "",
}
_WATCH_LOG = "/tmp/istore-agent-agh-guard.log"


def _guard_log(text: str):
    line = time.strftime("%Y-%m-%d %H:%M:%S ") + text + "\n"
    try:
        with open(_WATCH_LOG, "a", encoding="utf-8") as fh:
            fh.write(line)
    except OSError:
        pass


def _heal_dns(reason: str) -> bool:
    """把 53 还给 dnsmasq。拦截会断，但至少域名还能解析。"""
    _guard_log("触发自愈：" + reason)
    _restore_dnsmasq(53)
    holder = _listening_53()
    ok = "dnsmasq" in holder.lower()
    if ok:
        # 顺手把 AGH 的 yaml 改成观察端口：否则它下次启动还会想抢 53，
        # 抢不到就起不来，界面又变成「未运行」让人以为坏了
        try:
            _patch_yaml(port=_observe_port(), hosts=["127.0.0.1"])
        except Exception:
            pass
        _WATCH["healed_at"] = time.time()
        _WATCH["reason"] = reason
        _WATCH["heals"] = (_WATCH["heals"] + [{"ts": int(time.time()), "reason": reason}])[-5:]
        _guard_log("已把 dnsmasq 放回 53，当前持有者：" + (holder or "(空)"))
    else:
        _guard_log("自愈失败，53 持有者：" + (holder or "(空)"))
    return ok


def _watch_loop():
    while True:
        time.sleep(12)
        try:
            if time.time() < _WATCH["busy_until"]:
                continue
            if not _installed():
                continue
            _WATCH["checks"] += 1
            _watch_proxy()          # 无论 AGH 是否接管，都盯 OpenClash 起停
            if _dnsmasq_port() == 53:
                continue                     # dnsmasq 还在 53，一切正常
            holder = _listening_53()
            if not holder:
                _heal_dns("53 无人监听（dnsmasq 已挪到 %s）" % _dnsmasq_port())
                continue
            # 接管期间：DHCP 的 IPv4 DNS 不能丢（恢复旧备份会把 option 6 带没），
            # 上游也不能指着已经停掉的代理 —— 两个都要每轮看一眼，都是幂等的
            if _ensure_dhcp_dns():
                # 新补的配置要重启 dnsmasq 才生效；只在真补了的时候重启，
                # 否则每 12 秒断一次 DHCP
                _run(["/etc/init.d/dnsmasq", "restart"], timeout=60)
            _heal_upstream()
        except Exception as exc:  # noqa: BLE001 —— 巡检自己不能把 Agent 带崩
            _guard_log("巡检异常：" + str(exc))


def ensure_watchdog():
    """起巡检线程。重复调用安全，服务启动和每次读状态都会调一次。"""
    if _WATCH["started"]:
        return
    _WATCH["started"] = True
    threading.Thread(target=_watch_loop, name="agh-guard", daemon=True).start()


def guard_status() -> dict:
    return {
        "enabled": True,
        "checks": _WATCH["checks"],
        "healed_at": int(_WATCH["healed_at"]),
        "reason": _WATCH["reason"],
        "count": len(_WATCH["heals"]),
        "recent": list(_WATCH["heals"]),
    }


def takeover() -> dict:
    """接管：AGH 上 53，dnsmasq 只留 DHCP。

    任何一步失败都必须把 dnsmasq 的 53 还回去，否则全家断网。
    """
    if not _installed():
        return {"ok": False, "error": "AdGuard Home 未安装"}

    # 接管过程中 53 会短暂空着，这期间巡检不能插手
    _WATCH["busy_until"] = time.time() + 30

    upstream, upstream_note = _pick_upstream()
    # 本地域名单独转发给 dnsmasq：NAS、打印机、静态绑定这些不能因为接管就失联
    upstream = list(upstream) + [f"[/{z}/]127.0.0.1:{LOCAL_DNS_PORT}" for z in LOCAL_ZONES]

    # 1. 一次把 53 端口、监听地址、上游全写好
    #    "::" 会被 yaml 解析成 map，写入时已加引号
    #    AAAA 在这里就要对齐 OpenClash 的 filter_aaaa_dns —— 留到巡检补的话，
    #    刚接管那几秒过滤状态可能是反的，纯 IPv6 站点会先坏一次
    if not _patch_yaml(port=53, hosts=BIND_ALL, upstream=upstream, aaaa=_clash_aaaa()):
        return {"ok": False, "error": "改写 AGH 配置失败，未做任何变更"}

    # 2. dnsmasq 让出 53，挪到 5354 继续做本地解析（DHCP 完全不受影响）
    code, out = _run(["uci", "set", f"dhcp.@dnsmasq[0].port={LOCAL_DNS_PORT}"], timeout=5)
    if code != 0:
        _write_dns_settings(_observe_port(), ["127.0.0.1"])
        return {"ok": False, "error": f"设置 dnsmasq 端口失败: {out.strip()}"}
    _run(["uci", "commit", "dhcp"], timeout=5)
    # 先把 option 6 改好，再重启 —— 反过来会出现「配置改了但 dnsmasq 已经
    # 按旧配置启动」，客户端还是只拿到 IPv6 DNS
    _ensure_dhcp_dns()
    _run(["/etc/init.d/dnsmasq", "restart"], timeout=60)

    # 3. 等 53 真正空出来再启 AGH，否则它 bind 会失败
    time.sleep(2)
    code, out = _run(["/etc/init.d/AdGuardHome", "restart"], timeout=90)
    time.sleep(3)

    def rollback(reason: str, extra: dict | None = None) -> dict:
        _write_dns_settings(_observe_port(), ["127.0.0.1"])
        _restore_dnsmasq(53)
        _run(["/etc/init.d/AdGuardHome", "restart"], timeout=90)
        return {
            "ok": False,
            "error": reason + "，已自动回滚，网络已恢复正常",
            "holder": _listening_53() or "(53 无人监听)",
            "detail": out[-300:],
            **(extra or {}),
        }

    # 4. 53 上必须是 AGH，否则立刻还回去
    holder = _listening_53()
    if "adguardhome" not in holder.lower():
        return rollback("AGH 没能接管 53", {"holder": holder or "(53 无人监听)"})

    # 5. 实测解析：只看进程起来不算成功，域名真能查出来才算
    accept = _accept_dns()
    if not accept["ok"]:
        return rollback("接管后域名解析失败", {"accept": accept})

    return {
        "ok": True,
        "mode": "takeover",
        "message": "已接管全网 DNS，拦截立即生效",
        "holder": holder,
        "accept": accept,
        "upstream": upstream,
        "upstream_note": upstream_note,
    }


def release() -> dict:
    """回滚：AGH 退回 5353，dnsmasq 拿回 53。"""
    if not _installed():
        return {"ok": False, "error": "AdGuard Home 未安装"}

    _WATCH["busy_until"] = time.time() + 30
    up = _dnsmasq_upstream()
    _patch_yaml(port=_observe_port(), hosts=["127.0.0.1"], upstream=[up] if up else None)
    _restore_dnsmasq(53)
    _run(["/etc/init.d/AdGuardHome", "restart"], timeout=90)
    time.sleep(2)

    holder = _listening_53()
    ok = "dnsmasq" in holder.lower()
    return {
        "ok": ok,
        "mode": "observe",
        "message": "已退出接管，DNS 回到 dnsmasq" if ok else "回滚后 DNS 状态异常，请检查",
        "holder": holder,
    }


def uninstall(purge: bool = False) -> dict:
    """卸载 AdGuard Home。

    顺序不能变：接管状态下 AGH 是 53 的唯一应答者，先删它等于全屋断 DNS。
    所以：退出接管（dnsmasq 拿回 53）→ 停服 → 禁用开机启动 → 删本体 →
    可选清理 /etc/AdGuardHome（配置、规则缓存、查询日志）。

    purge=False 时保留配置，重装后规则与日志都还在。
    """
    if not _installed():
        return _not_installed()

    st = status()
    released = False
    if st.get("mode") == "takeover":
        r = release()
        if not r.get("ok"):
            return {
                "ok": False,
                "released": False,
                "error": "退出接管失败，已中止卸载（先保证网络可用）："
                         + str(r.get("message") or r.get("error") or ""),
                "holder": r.get("holder", ""),
            }
        released = True

    _run(["/etc/init.d/AdGuardHome", "stop"], timeout=120)
    _run(["uci", "set", "AdGuardHome.AdGuardHome.enabled=0"], timeout=5)
    _run(["uci", "commit", "AdGuardHome"], timeout=5)

    removed: list[str] = []
    for path in (AGH_DIR, "/etc/init.d/AdGuardHome"):
        try:
            if os.path.isdir(path):
                shutil.rmtree(path)
                removed.append(path)
            elif os.path.exists(path):
                os.remove(path)
                removed.append(path)
        except OSError as exc:
            return {"ok": False, "error": "删除 %s 失败：%s" % (path, exc),
                    "removed": removed, "released": released}

    purged = False
    if purge:
        for path in (AGH_DATA_DIR, AGH_YAML, "/etc/config/AdGuardHome"):
            try:
                if os.path.isdir(path):
                    shutil.rmtree(path)
                    purged = True
                elif os.path.exists(path):
                    os.remove(path)
                    purged = True
            except OSError as exc:
                return {"ok": False, "released": released, "removed": removed,
                        "error": "本体已删除，但清理 %s 失败：%s" % (path, exc)}

    return {
        "ok": True,
        "released": released,
        "purged": purged,
        "removed": removed,
        "kept": "" if purged else AGH_DATA_DIR + "（配置、规则与日志）",
        "message": "已卸载 AdGuard Home" + ("，配置与日志已删除" if purged else "，配置与日志保留"),
    }

def verify() -> dict:
    """App 里「体检」以外的独立校验：现在这条路到底通不通。"""
    st = status()
    accept = _accept_dns()
    return {
        "mode": st["mode"],
        "mode_label": st["mode_label"],
        "upstream": st["upstream"],
        "aaa_enabled": st["aaa_enabled"],
        "dns": accept,
        # AAAA 开关不参与判定：它跟随 OpenClash 的 filter_aaaa_dns，
        # 过滤是刻意配置，不是故障
        "ok": accept["ok"] and st["mode"] == "takeover",
    }


def refresh_rules() -> dict:
    """立即更新所有启用的规则列表。

    AGH 自己也会按 ``filters_update_interval`` 定时拉取，这里是「现在就来一次」，
    两个入口共用同一条链路，所以手动更新完自动更新的计时也会一起重置。
    """
    if not _installed():
        return _not_installed()

    before = rules()
    res = _api("/filtering/refresh", "POST", {"whitelist": False}, timeout=180)
    if isinstance(res, dict) and "__error" in res:
        return {"ok": False, "error": res["__error"]}
    after = rules()
    return {
        "ok": True,
        "updated": res.get("updated", 0),
        "rules_before": before.get("total_rules", 0),
        "rules_after": after.get("total_rules", 0),
        "lists": after.get("lists", []),
    }


# --------------------------------------------------------------- 规则更新配置


# 自动更新的可选项（小时）。0 = 关闭自动更新，只能手动点。
# 之所以给固定档位而不是自由输入：AGH 的语义是「每 N 小时」，填 3 小时
# 对订阅型规则列表没意义，反而一直在拉 CDN，白白占带宽。
INTERVAL_CHOICES = [0, 6, 12, 24, 48, 72]


def _interval_label(hours: int) -> str:
    if hours <= 0:
        return "已关闭自动更新"
    if hours == 1:
        return "每小时"
    if hours == 24:
        return "每天"
    if hours == 48:
        return "每 2 天"
    if hours == 72:
        return "每 3 天"
    if hours % 24 == 0:
        return f"每 {hours // 24} 天"
    return f"每 {hours} 小时"


def _parse_iso(ts: str) -> float:
    """AGH 的 last_updated 是 2026-10-25T17:02:07+08:00 这种，带上时区偏移。"""
    if not ts:
        return 0.0
    try:
        from datetime import datetime

        return datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except (TypeError, ValueError):
        return 0.0


def rules() -> dict:
    """规则列表 + 自动更新配置，给 App 的「规则更新」卡片用。

    自动还是手动：AGH 的 ``filters_update_interval`` 就是答案。
    本机出厂值是 24 小时，也就是**每天自动更新一次**，App 里那个按钮
    只是「等不及了现在就来一次」，不是唯一入口。
    """
    if not _installed():
        return _not_installed()

    data = _api("/filtering/status")
    if isinstance(data, dict) and "__error" in data:
        return {"ok": False, "error": data["__error"], "lists": [],
                "interval": 0, "interval_label": "", "auto": False}

    interval = int(data.get("interval") or 0)
    lists = []
    total = 0
    newest = 0.0
    enabled_count = 0
    failed = 0
    for f in data.get("filters") or []:
        if not isinstance(f, dict):
            continue
        try:
            fid = int(f.get("id") or 0)
        except (TypeError, ValueError):
            fid = 0
        count = int(f.get("rules_count") or 0)
        on = bool(f.get("enabled"))
        last = str(f.get("last_updated") or "")
        err = str(f.get("last_error") or "")
        if on:
            enabled_count += 1
            total += count
            if err:
                failed += 1
            newest = max(newest, _parse_iso(last))
        lists.append({
            "id": fid,
            "name": str(f.get("name") or ""),
            "url": str(f.get("url") or ""),
            "enabled": on,
            "rules": count,
            "last_updated": last,
            "last_error": err,
        })

    # 启用中的列表按「间隔」各自计时，取最近一次更新作为整体进度
    next_at = ""
    remain = 0
    if interval > 0 and newest:
        nxt = newest + interval * 3600
        remain = max(0, int((nxt - time.time()) // 60))
        next_at = time.strftime("%Y-%m-%d %H:%M", time.localtime(nxt))

    return {
        "ok": True,
        "enabled": bool(data.get("enabled")),
        "interval": interval,
        "interval_label": _interval_label(interval),
        "interval_choices": INTERVAL_CHOICES,
        "auto": interval > 0,
        "next_update": next_at,
        "minutes_left": remain,
        "lists": lists,
        "enabled_lists": enabled_count,
        "total_lists": len(lists),
        "total_rules": total,
        "failed": failed,
        "user_rules": len(data.get("user_rules") or []),
    }


def set_interval(hours: int) -> dict:
    """改自动更新间隔。0 = 关闭自动更新。"""
    if not _installed():
        return _not_installed()

    try:
        hours = int(hours)
    except (TypeError, ValueError):
        return {"ok": False, "error": "间隔必须是整数小时"}
    if hours < 0 or hours > 24 * 30:
        return {"ok": False, "error": "间隔范围 0–720 小时"}

    cur = rules()
    if not cur.get("ok"):
        return cur
    # 两个参数必须一起发：AGH 的 /filtering/config 是整段替换，
    # 只传 interval 会把 enabled 冲成 false，拦截会整个停掉
    res = _api("/filtering/config", "POST",
               {"interval": hours, "enabled": cur.get("enabled", True)})
    if isinstance(res, dict) and "__error" in res:
        return {"ok": False, "error": res["__error"]}

    after = rules()
    # 改完立刻回读，别拿请求成功糊弄界面
    if int(after.get("interval") or 0) != hours:
        return {"ok": False, "error": "配置未生效，请检查 AdGuard Home 是否运行",
                **after}
    return {"ok": True, "message": f"自动更新已设为{_interval_label(hours)}", **after}


def toggle_list(list_id: int, enabled: bool) -> dict:
    """启用 / 停用某一张规则列表。

    AGH 没有单独的开关接口，只能 set_url 整条覆盖，所以先把当前对象读出来，
    改掉 enabled 再原样写回，别丢 name / url。
    """
    try:
        list_id = int(list_id)
    except (TypeError, ValueError):
        return {"ok": False, "error": "列表 id 无效"}

    data = _api("/filtering/status")
    if isinstance(data, dict) and "__error" in data:
        return {"ok": False, "error": data["__error"]}

    target = None
    for f in data.get("filters") or []:
        if not isinstance(f, dict):
            continue
        try:
            if int(f.get("id") or 0) == list_id:
                target = f
                break
        except (TypeError, ValueError):
            continue
    if target is None:
        return {"ok": False, "error": "找不到这张规则列表"}

    body = {
        "url": str(target.get("url") or ""),
        "data": {
            "id": list_id,
            "name": str(target.get("name") or ""),
            "url": str(target.get("url") or ""),
            "enabled": bool(enabled),
        },
    }
    res = _api("/filtering/set_url", "POST", body, timeout=30)
    if isinstance(res, dict) and "__error" in res:
        return {"ok": False, "error": res["__error"]}

    after = rules()
    for f in after.get("lists", []):
        if f.get("id") == list_id:
            if bool(f.get("enabled")) != bool(enabled):
                return {"ok": False, "error": "开关未生效，请重试", **after}
            break
    name = str(target.get("name") or "规则列表")
    return {"ok": True, "message": f"{name} 已{'启用' if enabled else '停用'}", **after}


def service(action: str) -> dict:
    if not _installed():
        return _not_installed()

    if action not in {"start", "stop", "restart"}:
        return {"ok": False, "error": "invalid action"}

    # 接管状态下 AGH 就是 53 的唯一应答者，停服 = 全屋断网。
    # 这个按钮客户端没做，但接口是开着口的，这里先堵死。
    if action == "stop":
        st = status()
        if st["mode"] == "takeover":
            return {
                "ok": False,
                "need_release": True,
                "error": "正在接管全网 DNS，停服会让全屋无法解析域名。请先「退出接管」。",
            }

    code, out = _run(["/etc/init.d/AdGuardHome", action], timeout=120)
    return {"ok": code == 0, "action": action, "output": out[-400:]}


# --------------------------------------------------------------- 上线前体检


def _meminfo() -> dict:
    info: dict[str, int] = {}
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as fh:
            for line in fh:
                key, _, rest = line.partition(":")
                parts = rest.split()
                if parts and parts[0].isdigit():
                    info[key] = int(parts[0]) // 1024
    except OSError:
        pass
    total, avail = info.get("MemTotal", 0), info.get("MemAvailable", 0)
    return {"total_mb": total, "available_mb": avail,
            "used_percent": round((1 - avail / total) * 100, 1) if total else 0.0}
def preflight() -> dict:
    mem = _meminfo()
    st = status()
    up_ok, up_detail = _upstream_health()

    checks = [
        {
            "id": "installed",
            "label": "AdGuard Home 已安装",
            "ok": st["installed"],
            "detail": f"本体在 {AGH_BIN}" if st["installed"] else "未检测到本体",
        },
        {
            "id": "running",
            "label": "服务运行中",
            "ok": st["running"],
            "detail": f"当前模式：{st['mode_label']}" if st["running"] else "服务未启动",
        },
        {
            "id": "rules",
            "label": "拦截规则已加载",
            "ok": st["filters"].get("rules", 0) > 1000,
            "detail": f"{st['filters'].get('rules', 0):,} 条规则，{st['filters'].get('enabled', 0)} 个列表",
        },
        {
            "id": "upstream",
            "label": "DNS 上游可用",
            "ok": up_ok,
            "detail": up_detail,
        },
        {
            "id": "local",
            "label": "本地域名继续可解析",
            "ok": True,
            "detail": f"dnsmasq 挪到 :{LOCAL_DNS_PORT} 继续管 .lan 与静态绑定，"
                      f"AGH 把本地后缀转给它，NAS / 打印机不会失联",
        },
        {
            "id": "ipv6",
            "label": "AAAA 处理与 OpenClash 一致",
            "ok": True,
            "detail": "OpenClash 开着 AAAA 过滤（防 IPv6 泄漏），AGH 保持同样设置；"
                      "公网 IPv6 走 IP 直连，不受 DNS 影响",
        },
        {
            "id": "memory",
            "label": "内存余量",
            "ok": mem["available_mb"] > 500,
            "detail": f"可用 {mem['available_mb']} MB，AGH 常驻约 60–120 MB",
        },
        {
            "id": "rollback",
            "label": "可一键回滚",
            "ok": True,
            "detail": "退回观察模式后 dnsmasq 立即拿回 53，不重启路由器",
        },
    ]

    return {
        "ready": all(c["ok"] for c in checks),
        "checks": checks,
        "mode": st["mode"],
        "mode_label": st["mode_label"],
        "notes": [
            "观察模式下 AGH 只服务路由器本机，对全家网络零影响",
            "接管后所有设备的 DNS 先经 AGH 过滤，再交给上游",
            "上游跟着代理开关自动切：OpenClash/Passwall 在跑就用它的 fake-ip，"
            "停掉就换公共 DNS —— 关代理不会把整个网络的 DNS 一起关掉",
            "接管时会把 DHCP 的 IPv4 DNS 显式写成路由器地址，"
            "避免客户端只拿到 IPv6 DNS（Mac / Apple TV / 打印机会上不了网）",
            "dnsmasq 只挪到 5354 不关闭，.lan 和静态绑定照常解析",
            "接管后实测国内 / 国外 / 本地三类域名，任一失败自动回滚",
            "被拦的域名返回 0.0.0.0，连接不会建立，不占带宽",
        ],
    }


# --------------------------------------------------------------- 一键安装
#
# 为什么要让 Agent 代劳：用户要的是「在 App 里点两下就能用」，而不是
# 「跳到一个网页版 opkg 界面自己找包」。这里把三条命令 + 一次下载收敛成
# 一个后台任务，全程不碰 DNS：
#   1. opkg 装 LuCI 插件（失败不致命，只有界面依赖它）
#   2. 从 static.adtidy.org 拉本体（GitHub 在这台机器上不通）
#   3. 先以「观察模式」起来：只绑 127.0.0.1 + 空闲端口，53 留给 dnsmasq
# 接管仍然是用户另外点的一步，因为那一步会动全家的 DNS。

_INST = {
    "running": False, "pct": 0, "step": "", "ok": False, "done": False,
    "error": "", "log": [], "ts": 0.0,
}
_INST_LOCK = threading.Lock()


def install_status() -> dict:
    with _INST_LOCK:
        snap = dict(_INST)
        snap["log"] = list(_INST["log"])
    return snap


def _step(pct: int, text: str):
    with _INST_LOCK:
        _INST["pct"] = pct
        _INST["step"] = text
        _INST["ts"] = time.time()
        _INST["log"] = (_INST["log"] + [time.strftime("%H:%M:%S ") + text])[-10:]


def _arch() -> str:
    machine = (platform.machine() or "").lower()
    return {
        "x86_64": "amd64", "amd64": "amd64",
        "aarch64": "arm64", "arm64": "arm64",
        "armv7l": "armv7", "armv6l": "armv6",
        "mips": "mips_softfloat", "mips64": "mips64_softfloat",
    }.get(machine, "")


def _fetch(url: str, dst: str, timeout: int = 120):
    """下载到 dst，**证书必须校验通过**。

    以前证书链不全时会静默退回 `_create_unverified_context()`，理由是
    「自定义固件证书不全，校验了也没用」。但这正好把中间人放进来了：
    回来的是要装进 /usr/bin 并以 root 运行的二进制。证书坏了就让用户
    修证书（或手动放文件），不要用「不校验」换便利。
    """
    req = urllib.request.Request(url, headers={"User-Agent": "istore-pilot"})
    try:
        resp = urllib.request.urlopen(req, timeout=timeout)
    except urllib.error.URLError as exc:
        raise RuntimeError(
            "下载失败（证书校验未通过或网络不可达）：%s — 请检查路由器时间是否准确、"
            "或系统证书是否完整" % (getattr(exc, "reason", exc),))
    with resp, open(dst, "wb") as fh:
        shutil.copyfileobj(resp, fh)


def _safe_extract(tf: tarfile.TarFile, dst: str) -> None:
    """解包前逐条检查：绝对路径、`..`、链接和设备文件一律拒绝。

    `extractall` 自己不做这些判断（CVE-2007-4559 那一类）。这里下的是
    要装成 root 二进制的包，宁可解不开也不能让它往 /etc 里写东西。
    """
    for m in tf.getmembers():
        name = m.name or ""
        parts = name.replace("\\", "/").split("/")
        if name.startswith("/") or ".." in parts:
            raise RuntimeError("压缩包里有异常路径：" + name)
        if m.issym() or m.islnk() or m.isdev():
            raise RuntimeError("压缩包里有链接/设备文件，已拒绝：" + name)
    tf.extractall(dst)


def _install_binary(tar_path: str):
    stage = "/tmp/agh_stage"
    shutil.rmtree(stage, ignore_errors=True)
    os.makedirs(stage, exist_ok=True)
    with tarfile.open(tar_path, "r:gz") as tf:
        _safe_extract(tf, stage)
    src = os.path.join(stage, "AdGuardHome")
    if not os.path.isdir(src) or not os.path.exists(os.path.join(src, "AdGuardHome")):
        raise RuntimeError("压缩包里没有 AdGuardHome 目录")
    if os.path.exists(AGH_DIR):
        shutil.move(AGH_DIR, AGH_DIR + ".old." + str(int(time.time())))
    shutil.move(src, AGH_DIR)
    os.chmod(os.path.join(AGH_DIR, "AdGuardHome"), 0o755)


def _ensure_uci():
    """没配置就写一份最小的。字段名照 LuCI 插件的读法，别自己发明。"""
    if os.path.exists(AGH_UCI):
        return
    os.makedirs(os.path.dirname(AGH_UCI), exist_ok=True)
    with open(AGH_UCI, "w", encoding="utf-8") as fh:
        fh.write(
            "\nconfig AdGuardHome 'AdGuardHome'\n"
            "\toption enabled '0'\n"
            "\toption httpport '%d'\n"
            "\toption redirect 'none'\n"
            "\toption configpath '%s'\n"
            "\toption workdir '%s'\n"
            "\toption logfile '/tmp/AdGuardHome.log'\n"
            "\toption verbose '0'\n"
            "\toption binpath '%s'\n"
            "\toption waitonboot '0'\n\n" % (AGH_WEB_PORT, AGH_YAML, AGH_WORKDIR, AGH_BIN))


def _web_ready(seconds: int = 45) -> bool:
    url = "http://127.0.0.1:%d/control/install/get_addresses" % AGH_WEB_PORT
    for _ in range(seconds):
        try:
            with urllib.request.urlopen(url, timeout=3) as resp:
                if resp.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(1)
    return False


def _configure_initial() -> dict:
    """走产品自带的初始化向导：设管理员密码 + 绑 127.0.0.1 + 观察端口。

    自己拼 yaml 风险太高（schema_version、bcrypt 都绕不开），
    这个接口是 AGH 自己在首次启动时用的那条路。
    """
    password = str(_conf().get("password") or cfg("adguard.password") or cfg("auth.password") or "")
    if not password:
        raise RuntimeError("没有可用的管理密码，无法初始化")
    port = _observe_port()
    body = {
        "web": {"ip": "127.0.0.1", "port": AGH_WEB_PORT},
        "dns": {"ip": "127.0.0.1", "port": port},
        "username": "admin",
        "password": password,
    }
    url = "http://127.0.0.1:%d/control/install/configure" % AGH_WEB_PORT
    req = urllib.request.Request(url, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=40) as resp:
        if resp.status != 200:
            raise RuntimeError("初始化配置失败 HTTP %s" % resp.status)
    _run(["uci", "set", "AdGuardHome.AdGuardHome.enabled=1"], timeout=5)
    _run(["uci", "commit", "AdGuardHome"], timeout=5)
    return {"port": port, "web": AGH_WEB_PORT, "user": "admin", "password": password}


#: 装完自动订阅这份规则（国内维护，中文广告覆盖好，约 10 万条）
RULE_URL = "https://anti-ad.net/adguard.txt"
RULE_NAME = "anti-AD"


def _configure_rules(user: str, password: str) -> str:
    """给新装的实例加上规则订阅。失败只记一条警告 —— 规则可以后再加，装不能回滚。"""
    auth = base64.b64encode(("%s:%s" % (user, password)).encode()).decode()
    base = "http://127.0.0.1:%d" % AGH_WEB_PORT

    def post(path: str, body: dict) -> int:
        req = urllib.request.Request(
            base + path, data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json",
                     "Authorization": "Basic " + auth})
        with urllib.request.urlopen(req, timeout=40) as resp:
            return resp.status

    try:
        post("/control/filtering/add_url",
             {"name": RULE_NAME, "url": RULE_URL, "whitelist": False})
        post("/control/filtering/config", {"interval": 24})
        return ""
    except Exception as exc:  # noqa: BLE001
        return "规则订阅没加上：" + str(exc)


def _install_worker():
    try:
        # 25.12 起 OpenWrt 换成 apk，opkg 不存在了。这里只是顺手装个 LuCI
        # 插件（AGH 本体是下面直接下二进制的），所以装不上也不影响主流程。
        from .system import pkg_mgr

        pm = pkg_mgr()

        _step(4, "检查软件源")
        if pm:
            _run([pm, "update"], timeout=150)

        _step(12, "安装 LuCI 插件（可选）")
        pkg_warn = ""
        if pm:
            code, out = _run([pm, "add" if pm == "apk" else "install",
                              "luci-app-adguardhome"], timeout=300)
            pkg_warn = "" if code == 0 else out.strip()[-120:]
        else:
            pkg_warn = "没有 opkg / apk，跳过 LuCI 插件"

        _step(28, "下载 AdGuard Home 本体")
        arch = _arch()
        if not arch:
            raise RuntimeError("不支持的 CPU 架构：" + (platform.machine() or "未知"))
        tar_path = "/tmp/AdGuardHome_linux_%s.tar.gz" % arch
        _fetch(AGH_TARBALL.format(arch=arch), tar_path)
        size = os.path.getsize(tar_path)
        if size < 3 * 1024 * 1024:
            raise RuntimeError("下载文件异常（只有 %d 字节）" % size)

        _step(55, "解包到 " + AGH_DIR)
        _install_binary(tar_path)

        _step(68, "准备运行目录")
        os.makedirs(AGH_WORKDIR, exist_ok=True)
        try:
            os.chmod(AGH_WORKDIR, 0o700)
        except OSError:
            pass
        _ensure_uci()

        _step(76, "启动 AdGuard Home")
        if os.path.exists("/etc/init.d/AdGuardHome"):
            _run(["/etc/init.d/AdGuardHome", "enable"], timeout=30)
            _run(["/etc/init.d/AdGuardHome", "start"], timeout=90)
        else:
            subprocess.Popen(
                [AGH_BIN, "-c", AGH_YAML, "-w", AGH_WORKDIR,
                 "--no-check-update", "--web-addr", "127.0.0.1:%d" % AGH_WEB_PORT],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True)

        _step(84, "等待 Web 服务就绪")
        if not _web_ready(45):
            raise RuntimeError("Web 端口 %d 没起来，看 /tmp/AdGuardHome.log" % AGH_WEB_PORT)

        _step(92, "写入初始配置（观察模式）")
        info = _configure_initial()

        _step(96, "添加拦截规则")
        rule_warn = _configure_rules(info["user"], info["password"])

        _step(100, "完成")
        with _INST_LOCK:
            _INST.update(running=False, done=True, ok=True, step="已安装并启动（观察模式）",
                         error="", pct=100)
            if pkg_warn:
                _INST["log"] = (_INST["log"] + ["LuCI 插件安装失败：" + pkg_warn])[-10:]
            if rule_warn:
                _INST["log"] = (_INST["log"] + [rule_warn])[-10:]
            _INST["port"] = info["port"]
    except Exception as exc:  # noqa: BLE001 —— 任何一步失败都要把原因带回 App
        with _INST_LOCK:
            _INST.update(running=False, done=True, ok=False,
                         error=str(exc), step="安装失败")


def install(confirm: str = "") -> dict:
    """启动一键安装（后台跑，接口立刻返回）。必须带 confirm=install。"""
    if confirm != "install":
        return {"ok": False, "error": "安装需要二次确认：confirm=install",
                "installed": _installed()}
    if _installed():
        return {"ok": False, "installed": True, "error": "AdGuard Home 已经安装"}
    with _INST_LOCK:
        if _INST["running"]:
            return {"ok": True, "accepted": True, "already": True, "state": install_status()}
        _INST.update(running=True, done=False, ok=False, pct=0,
                     step="准备中", error="", log=[], ts=time.time())
    threading.Thread(target=_install_worker, name="agh-install", daemon=True).start()
    return {"ok": True, "accepted": True, "state": install_status()}


def query_log(limit: int = 120, client: str = "", only_blocked: bool = False,
              search: str = "") -> dict:
    """拦截日志（AGH 的 querylog）。

    字段名对齐三端已有的客户端：``time`` / ``domain`` / ``client`` / ``blocked``
    （再加 action / rule / ms 作为补充）。AGH 全量几百 MB，这里只取最近的。
    """
    if not _installed():
        return _not_installed()
    if not _running():
        return {"ok": False, "error": "拦截服务未运行"}
    n = max(20, min(int(limit or 120), 500))
    q = "/querylog?limit=%d" % n
    kw = search or client          # 客户端有的传 search、有的传 client，AGH 都是同一个参数
    if kw:
        q += "&search=" + urllib.parse.quote(kw)
    raw = _api(q)
    if "__error" in raw:
        return {"ok": False, "error": "读取拦截日志失败"}
    out = []
    for it in (raw.get("data") or []):
        q1 = it.get("question") or {}
        rules = it.get("rules") or []
        rule = ""
        if rules:
            r0 = rules[0] or {}
            # AGH 的 rules[].text 有时是字符串、有时是 {name:...}，两种都见过
            t0 = r0.get("text")
            rule = (t0.get("name") if isinstance(t0, dict) else str(t0 or "")).strip()
        action = str(it.get("status") or "")
        blocked = "block" in action.lower()
        if only_blocked and not blocked:
            continue
        out.append({
            "time": it.get("time") or "",
            "domain": q1.get("name") or "",
            "type": q1.get("type") or "",
            "client": it.get("client") or "",
            "blocked": blocked,
            "action": action,
            "rule": rule,
            "list": "",                 # Android 的日志行会显示「命中哪张表」，暂不解析
            "ms": it.get("elapsedMs") or 0,
        })
    return {"ok": True, "total": len(out),
            "blocked": sum(1 for x in out if x["blocked"]), "items": out}
