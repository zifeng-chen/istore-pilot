#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""版本号一致性自检：App 三端一致 + Agent 可独立领先。

App（Android / HarmonyOS / iOS）三端的 versionName 与 versionCode 必须一致，
任何一个端落后都会让产物自相矛盾（工程写 0.4.7、HAP 清单写 2.13.1 之类）。

Agent 是路由器后端，**向后兼容**（新 agent 能服务旧 App），所以 agent 版本
可以独立前进、领先 App —— 这是「只更新 agent、App 不发版」的正常形态。
只有 agent 落后于 App 才报错（新 App 调新接口连旧 agent 会 404）。

用法：
    python scripts/check_version.py        # 一致则 OK，不一致 exit 1
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# App 三端：versionName / versionCode 两套必须各自一致
SOURCES = [
    ("android  versionName", "android/app/build.gradle", r'versionName\s+"([^"]+)"'),
    ("android  versionCode", "android/app/build.gradle", r"versionCode\s+(\d+)"),
    ("harmony  app.versionName", "harmony/AppScope/app.json5", r'"versionName"\s*:\s*"([^"]+)"'),
    ("harmony  app.versionCode", "harmony/AppScope/app.json5", r'"versionCode"\s*:\s*(\d+)'),
    ("harmony  oh-package(根)", "harmony/oh-package.json5", r'^\s*"version"\s*:\s*"([^"]+)"'),
    ("harmony  oh-package(entry)", "harmony/entry/oh-package.json5", r'^\s*"version"\s*:\s*"([^"]+)"'),
    ("ios      VERSION", "ios/gen_project.py", r'^VERSION\s*=\s*"([^"]+)"'),
    ("ios      BUILD", "ios/gen_project.py", r'^BUILD\s*=\s*"?(\d+)"?'),
    ("ios      pbxproj MARKETING", "ios/IStorePilot.xcodeproj/project.pbxproj",
     r'MARKETING_VERSION\s*=\s*"?([^";]+)"?;'),
    ("ios      pbxproj CURRENT", "ios/IStorePilot.xcodeproj/project.pbxproj",
     r'CURRENT_PROJECT_VERSION\s*=\s*"?(\d+)"?;'),
]

# agent 版本：独立，可领先 App（向后兼容），但不能落后
AGENT = ("agent    VERSION", "agent/server.py", r'^VERSION\s*=\s*"([^"]+)"')


def grab(rel, pat):
    path = os.path.join(ROOT, rel)
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        s = f.read()
    m = re.search(pat, s, flags=re.M)
    return m.group(1) if m else None


def vtuple(s):
    """'0.4.7' / '0.4.8-beta03' -> (0, 4, 7) / (0, 4, 8)，只比正式三段。"""
    return tuple(int(x) for x in re.sub(r"[-+].*", "", s).split("."))


def main():
    names, codes, bad = [], [], []
    for label, rel, pat in SOURCES:
        val = grab(rel, pat)
        if val is None:
            bad.append(f"{label:28} ----  读取失败（{rel}）")
            continue
        (codes if ("Code" in label or "BUILD" in label or "CURRENT" in label)
         else names).append(val)
        print(f"{label:28} {val}")

    agent = grab(AGENT[1], AGENT[2])
    if agent is None:
        bad.append(f"{AGENT[0]:28} ----  读取失败（{AGENT[1]}）")
    else:
        print(f"{AGENT[0]:28} {agent}")

    problems = []
    if len(set(names)) > 1:
        problems.append(f"App 语义版本不一致：{sorted(set(names))}")
    if len(set(codes)) > 1:
        problems.append(f"versionCode 不一致：{sorted(set(codes))}")
    # agent 可领先 App（向后兼容），但不能落后
    if agent is not None and names and vtuple(agent) < vtuple(names[0]):
        problems.append(
            f"agent {agent} 落后于 App {names[0]}（新 App 连旧 agent 会不兼容）")
    problems += bad

    print()
    if problems:
        for p in problems:
            print("!! " + p)
        print("\n修复：python scripts/bump_version.py --set <X.Y.Z>  （同步三端 + agent）")
        print("      python scripts/bump_version.py --agent      （只升 agent）")
        return 1

    print(f"OK  App {names[0]}（versionCode {codes[0]}）  agent {agent}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
