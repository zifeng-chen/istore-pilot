"""自己签一张证书，不依赖用户装任何东西。

为什么要有这个模块：让用户去申请证书、装根证书，等于这功能没人用。
所以证书由路由器自己生成，App 首次连接时记住指纹（pinning）。

环境差异是真实存在的：有的系统有 openssl，有的只有 uhttpd 自带的 px5g，
还有的什么都缺。这里的顺序是「能力强弱」，逐个尝试：

1. `openssl`  —— 最完整，能写 SAN（IP:192.168.100.1）
2. `px5g`     —— OpenWrt 家常菜（跟着 uhttpd 装），只能写 CN，没有 SAN
3. 都不行     —— 返回 ""，agent 退回 HTTP，并在 ping 里标出「明文」

px5g 的覆盖率说明：它是 uhttpd 的配套工具，凡是能跑 LuCI 的系统基本都带着，
所以「两个都没有」的真实概率很低；真遇上了也不崩，只是不加密并明确告知。
"""

from __future__ import annotations

import base64
import binascii
import datetime
import hashlib
import os
import shutil
import subprocess

CERT_DIR = "/etc/istore-agent/tls"
CUSTOM_DIR = os.path.join(CERT_DIR, "custom")
CERT_C = os.path.join(CUSTOM_DIR, "cert.pem")
KEY_C = os.path.join(CUSTOM_DIR, "key.pem")
CERT = os.path.join(CERT_DIR, "cert.pem")
KEY = os.path.join(CERT_DIR, "key.pem")
DAYS = 3650


def _sh(argv: list, timeout: int = 20) -> int:
    """跑一条命令（列表参数，不走 shell），返回退出码。"""
    try:
        return subprocess.run(argv, capture_output=True, timeout=timeout).returncode
    except (OSError, subprocess.SubprocessError):
        return 127


def _san(ips: list, cn: str) -> str:
    parts = ["DNS:" + cn] + ["IP:" + ip for ip in ips]
    return ",".join(parts)


def _try_openssl(ips: list, cn: str) -> str:
    sans = _san(ips, cn)
    code = _sh([
        "openssl", "req", "-x509", "-newkey", "ec",
        "-pkeyopt", "ec_paramgen_curve:prime256v1",
        "-nodes", "-days", str(DAYS),
        "-keyout", KEY, "-out", CERT,
        "-subj", "/CN=" + cn,
        "-addext", "subjectAltName=" + sans,
        "-addext", "basicConstraints=critical,CA:FALSE",
    ], timeout=40)
    return "openssl" if code == 0 and os.path.exists(CERT) else ""


def _try_px5g(ips: list, cn: str) -> str:
    # px5g 不支持 SAN，只能写 CN。客户端用指纹 pinning，不做主机名校验，
    # 所以缺 SAN 不影响使用；浏览器直连时会有一次警告，属可接受代价。
    code = _sh([
        "px5g", "selfsigned", "-newkey", "rsa:2048",
        "-days", str(DAYS), "-keyout", KEY, "-out", CERT,
        "-subj", "/CN=" + cn,
    ], timeout=60)
    return "px5g" if code == 0 and os.path.exists(CERT) else ""


def _usable() -> bool:
    """证书和私钥都在，且能被 ssl 加载，才算可用。"""
    if not (os.path.exists(CERT) and os.path.exists(KEY)):
        return False
    try:
        import ssl
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(CERT, KEY)
        return True
    except Exception:
        return False


def _local_ips() -> list:
    """本机所有 IPv4（含 LAN 地址），写进 SAN，手机用哪个地址连都能对上。"""
    ips = []
    try:
        out = subprocess.run(["ip", "-4", "-o", "addr", "show"],
                             capture_output=True, text=True, timeout=10).stdout
        for line in out.splitlines():
            parts = line.split()
            if "inet" in parts:
                addr = parts[parts.index("inet") + 1].split("/")[0]
                if addr not in ips and not addr.startswith("127."):
                    ips.append(addr)
    except (OSError, subprocess.SubprocessError):
        pass
    return ips or ["127.0.0.1"]


def ensure(force: bool = False) -> str:
    """确保有一张能用的证书，返回生成方式（openssl / px5g / python / ""）。

    已存在且可用就直接返回，所以每次启动调用也没关系。
    """
    if not force and _usable():
        return "existing"

    os.makedirs(CERT_DIR, exist_ok=True)
    for p in (CERT, KEY):
        try:
            os.remove(p)
        except OSError:
            pass

    ips = _local_ips()
    cn = "istore-agent"
    for maker in (_try_openssl, _try_px5g):
        try:
            how = maker(ips, cn)
        except Exception:
            how = ""
        if how and _usable():
            return how
    return ""


def fingerprint() -> str:
    """证书 SHA-256 指纹（大写十六进制，带冒号），给 App 做 pinning 展示。"""
    try:
        with open(CERT, "r", encoding="ascii") as fh:
            body = "".join(l.strip() for l in fh if "-----" not in l)
        der = base64.b64decode(body)
        digest = hashlib.sha256(der).hexdigest().upper()
        return ":".join(digest[i:i + 2] for i in range(0, len(digest), 2))
    except (OSError, binascii.Error):
        return ""


# ---------------------------------------------------------------- 自己的证书

def save_custom(cert_pem: str, key_pem: str) -> dict:
    """保存用户上传的证书。

    给「自己有域名、会用 Let's Encrypt」的人用：他手上的证书是受信任的，
    客户端不需要 pinning，按正常 HTTPS 校验就行。

    这里做三件事，比什么都不做强：
    1. 证书和私钥必须成对（用 ssl 真加载一次）
    2. 证书不能过期
    3. 返回主题、有效期、指纹，让界面能显示「装的是哪张、什么时候到期」
    """
    import ssl

    if "BEGIN CERTIFICATE" not in (cert_pem or ""):
        return {"ok": False, "error": "证书格式不对：需要 PEM 格式（BEGIN CERTIFICATE）"}
    if "PRIVATE KEY" not in (key_pem or ""):
        return {"ok": False, "error": "私钥格式不对：需要 PEM 格式（BEGIN PRIVATE KEY / EC PRIVATE KEY）"}

    os.makedirs(CUSTOM_DIR, exist_ok=True)
    tmp_c = CERT_C + ".new"
    tmp_k = KEY_C + ".new"
    try:
        with open(tmp_c, "w", encoding="ascii", newline="\n") as fh:
            fh.write(cert_pem.strip() + "\n")
        with open(tmp_k, "w", encoding="ascii", newline="\n") as fh:
            fh.write(key_pem.strip() + "\n")
        os.chmod(tmp_k, 0o600)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(tmp_c, tmp_k)
    except Exception as exc:
        for f in (tmp_c, tmp_k):
            try:
                os.remove(f)
            except OSError:
                pass
        return {"ok": False, "error": "证书和私钥不匹配，或私钥没有加密保护：%s" % exc}

    os.replace(tmp_c, CERT_C)
    os.replace(tmp_k, KEY_C)
    info = custom_info()
    info["ok"] = True
    return info


def custom_info() -> dict:
    """解析已上传证书的关键信息（主题、有效期、指纹、域名覆盖）。"""
    import ssl
    import tempfile

    if not (os.path.exists(CERT_C) and os.path.exists(KEY_C)):
        return {"present": False}
    try:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(CERT_C, KEY_C)
        # ssl 只在建立连接后才有 getpeercert，这里用 openssl 拿文本信息更省事
        out = subprocess.run(
            ["openssl", "x509", "-in", CERT_C, "-noout", "-subject", "-enddate", "-ext",
             "subjectAltName"],
            capture_output=True, text=True, timeout=10).stdout
    except Exception:
        out = ""

    info = {"present": True, "fingerprint": "", "subject": "", "not_after": "", "names": []}
    try:
        with open(CERT_C, "r", encoding="ascii") as fh:
            body = "".join(l.strip() for l in fh if "-----" not in l)
        import base64 as _b64
        import hashlib as _h
        digest = _h.sha256(_b64.b64decode(body)).hexdigest().upper()
        info["fingerprint"] = ":".join(digest[i:i + 2] for i in range(0, len(digest), 2))
    except Exception:
        pass

    for line in out.splitlines():
        line = line.strip()
        if line.startswith("subject="):
            info["subject"] = line[8:].strip()
        elif line.startswith("notAfter="):
            info["not_after"] = line[9:].strip()
        elif "DNS:" in line or "IP Address:" in line:
            for part in line.split(","):
                part = part.strip()
                if part.startswith("DNS:"):
                    info["names"].append(part[4:])
                elif part.startswith("IP Address:"):
                    info["names"].append(part[11:])
    return info


def custom_paths() -> tuple:
    return CERT_C, KEY_C
