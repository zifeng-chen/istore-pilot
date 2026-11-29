"""LuCI 页面用的命令行开关：让路由器后台也能拧这个旋钮。

为什么不直接在页面里调 Agent 的 HTTP 接口：那需要 Bearer 令牌，
而 LuCI 页面是拿不到令牌的（它只有自己的 session）。所以做成「页面 →
本地命令 → 改配置 → 重启服务」，认证沿用 LuCI 自己的登录态。

用法：
    python3 -m agent.tlscli status
    python3 -m agent.tlscli on
    python3 -m agent.tlscli off
    python3 -m agent.tlscli mode auto|custom
    python3 -m agent.tlscli upload <cert.pem> <key.pem> [域名]
"""

from __future__ import annotations

import json
import sys

from . import config, tlscert


def _state() -> dict:
    c = config.get("tls", {}) or {}
    mode = c.get("mode") or "auto"
    return {
        "enabled": bool(c.get("enabled")),
        "mode": mode,
        "port": int(c.get("port", 8444)),
        "domain": c.get("domain", ""),
        "custom": tlscert.custom_info(),
    }


def main(argv: list) -> int:
    cmd = argv[1] if len(argv) > 1 else "status"
    conf = config.load()
    tls = conf.get("tls", {}) or {}
    tls.setdefault("port", 8444)
    tls.setdefault("mode", "auto")

    if cmd == "on":
        tls["enabled"] = True
    elif cmd == "off":
        tls["enabled"] = False
    elif cmd == "mode":
        want = argv[2] if len(argv) > 2 else "auto"
        if want not in ("auto", "custom"):
            print(json.dumps({"ok": False, "error": "mode 只能是 auto / custom"}))  # style-ok
            return 1
        tls["mode"] = want
        # 选自定义模式但还没传证书时，先把加密关掉，免得服务起不来
        if want == "custom" and not (tls.get("cert") or tlscert.custom_info().get("present")):
            tls["enabled"] = False
    elif cmd == "upload":
        if len(argv) < 4:
            print(json.dumps({"ok": False, "error": "用法：upload <cert> <key> [域名]"}))  # style-ok
            return 1
        try:
            cert_pem = open(argv[2], encoding="utf-8").read()
            key_pem = open(argv[3], encoding="utf-8").read()
        except OSError as exc:
            print(json.dumps({"ok": False, "error": "读不到文件：%s" % exc}))  # style-ok
            return 1
        res = tlscert.save_custom(cert_pem, key_pem)
        if not res.get("ok"):
            print(json.dumps(res, ensure_ascii=False))  # style-ok
            return 1
        tls["mode"] = "custom"
        if len(argv) > 4 and argv[4].strip():
            tls["domain"] = argv[4].strip()
    elif cmd != "status":
        print(json.dumps({"ok": False, "error": "未知命令：%s" % cmd}))  # style-ok 命令行输出
        return 1

    conf["tls"] = tls
    if cmd != "status":
        config.save(conf)
    print(json.dumps(dict(_state(), ok=True), ensure_ascii=False))  # style-ok 给 LuCI 读 JSON
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
