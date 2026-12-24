#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 TokenHub 新 key 写入本地 .env，并自动跑语言+TTS 测试。

用法：先复制浏览器里的新 API Key（Ctrl+C），再双击 setup_key.bat（或运行 python setup_key.py）。
脚本不会把 key 打印到屏幕，也不会把 key 发到网络以外的地方（仅测试时按正常请求发给腾讯云 TokenHub）。
"""
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent
ENV = ROOT / ".env"
EXAMPLE = ROOT / ".env.example"


def read_clipboard():
    try:
        import tkinter
        root = tkinter.Tk()
        root.withdraw()
        text = root.clipboard_get()
        root.destroy()
        return (text or "").strip()
    except Exception:
        return ""


def read_hidden():
    import getpass
    return getpass.getpass("请粘贴新的 TokenHub API Key（不回显）: ").strip()


def main():
    print("=" * 56)
    print("TokenHub 新 API Key 本地配置（key 不会显示/发送到聊天）")
    print("=" * 56)
    print("请先在浏览器里复制【新建的】TokenHub API Key（Ctrl+C）。")
    print("正在读取剪贴板...")
    key = read_clipboard()
    if not key:
        print("没读到剪贴板内容，改为手动输入（不回显）。")
        key = read_hidden()
    key = key.strip().strip('"').strip("'")
    if not re.fullmatch(r"sk-[A-Za-z0-9_\-]{20,}", key):
        print("[×] 剪贴板里的内容不像 TokenHub API Key（应以 sk- 开头，且不是旧 key）。")
        print("    请重新复制【新建的】key，再双击 setup_key.bat。")
        return 1
    print(f"[✓] 已读取 key：sk- 开头，长度 {len(key)}（不显示内容）")

    # 用 .env.example 作模板；清空分能力 key，避免旧 key 残留
    if EXAMPLE.exists():
        template = EXAMPLE.read_text(encoding="utf-8")
    else:
        template = "TOKENHUB_BASE_URL=https://tokenhub.tencentmaas.com/v1\nTOKENHUB_API_KEY=\n"
    lines = []
    for line in template.splitlines():
        if line.startswith("TOKENHUB_API_KEY="):
            lines.append("TOKENHUB_API_KEY=" + key)
        elif line.startswith("TOKENHUB_KEY_"):
            lines.append(line.split("=", 1)[0] + "=")
        else:
            lines.append(line)
    ENV.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"[✓] 已写入本地：{ENV}")
    print("[i] 旧 .env 已被覆盖；key 只在本地，不要发聊天/仓库。")
    print("-" * 56)

    # 自动跑语言 + TTS（用当前 Python 解释器）
    test = ROOT / "test_tokenhub.py"
    for cmd in (["lang"], ["tts"]):
        print(f"\n>>> 测试 {cmd[0]}")
        r = subprocess.run([sys.executable, str(test)] + cmd, cwd=str(ROOT))
        if r.returncode != 0:
            print(f"[!] {cmd[0]} 返回码 {r.returncode}；把上面的错误发我（不要带 key）。")
    print("\n完成：把上面的结果截图/文字发我；不要发 key。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
