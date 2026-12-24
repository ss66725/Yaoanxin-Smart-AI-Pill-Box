#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""TokenHub 最小验证脚本（腾讯云大模型服务平台）。

用法：
  copy .env.example .env 后填入新的 TokenHub API Key（不要把 .env 发到聊天/仓库）
  python test_tokenhub.py lang
  python test_tokenhub.py tts
  python test_tokenhub.py asr
  python test_tokenhub.py vision 药盒.jpg

注意：
  - 只依赖 Python 标准库；不需要 pip install。
  - 脚本不会打印 key；请勿把 .env 、音频/图片里的隐私内容提交到公开仓库。
  - ASR/TTS/视觉模型可能按量计费；先确认免费额度/后付费设置，别一次跑大文件。
  - TokenHub 没有独立 OCR；用 vision 模型读药盒/标签；人脸核验不在此平台。
"""
import argparse
import base64
import json
import mimetypes
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def load_env(path: Path):
    env = {}
    if not path.exists():
        return env
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        v = v.strip().strip('"').strip("'")
        env[k.strip()] = v
    return env


ENV = load_env(ROOT / ".env")
BASE = (ENV.get("TOKENHUB_BASE_URL") or "https://tokenhub.tencentmaas.com/v1").rstrip("/")


def api_key(name: str) -> str:
    """按能力取 key；找不到回落 TOKENHUB_API_KEY。"""
    return ENV.get(f"TOKENHUB_KEY_{name}") or ENV.get("TOKENHUB_API_KEY") or ""


def model(cap: str, default: str) -> str:
    return ENV.get(f"TOKENHUB_{cap}_MODEL") or default


def call(path: str, key: str, payload: dict, timeout: int = 120):
    if not key:
        print(f"[×] 没有 {path} 的 API Key：请在 .env 里填 TOKENHUB_API_KEY 或分能力 key")
        return None
    url = BASE + path
    req = urllib.request.Request(
        url,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={
            "Authorization": "Bearer " + key,
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            print(f"[HTTP {resp.status}] {url}")
            return json.loads(raw)
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        print(f"[HTTP {e.code}] {url}")
        try:
            data = json.loads(raw)
            err = data.get("error") or data
            print("错误：", json.dumps(err, ensure_ascii=False)[:1000])
        except Exception:
            print("错误：", raw[:1000])
        return None
    except Exception as e:
        print("[×] 请求失败：", repr(e))
        return None


def cmd_lang(_args):
    key = api_key("LANG")
    m = model("LANG", "hy4-flash")
    d = call(
        "/chat/completions",
        key,
        {
            "model": m,
            "messages": [{"role": "user", "content": "只回复四个字：语言可用"}],
            "max_tokens": 256,
            "temperature": 0,
        },
    )
    if not d:
        return
    try:
        ch = d["choices"][0]
        print("model =", m)
        print("finish_reason =", ch.get("finish_reason"))
        print("content =", repr(ch["message"].get("content")))
        if ch["message"].get("reasoning_content"):
            print("reasoning =", repr(ch["message"]["reasoning_content"])[:200])
        print("[✓] 语言模型可调用")
    except Exception:
        print("返回：", json.dumps(d, ensure_ascii=False)[:1000])


def cmd_tts(_args):
    key = api_key("TTS")
    m = model("TTS", "tenlai-tts-v1.0")
    d = call(
        "/tenlai/ttsproxy/text_to_voice",
        key,
        {
            "model": m,
            "text": "该吃药了，阿司匹林一片。",
            "voice_setting": {
                "voice_id": int(ENV.get("TOKENHUB_TTS_VOICE_ID") or 402000),
                "speed": 1,
                "volume": 0,
            },
            "audio_setting": {"sample_rate": 16000},
            "output_format": "mp3",
        },
    )
    if not d:
        return
    try:
        url = d["data"]["audio_url"]
    except Exception:
        print("返回：", json.dumps(d, ensure_ascii=False)[:1000])
        return
    out = ROOT / "tts_test.mp3"
    try:
        with urllib.request.urlopen(url, timeout=120) as r:
            out.write_bytes(r.read())
        print(f"[✓] TTS 成功，已保存：{out}（{out.stat().st_size} 字节）")
        print("    下一步可以运行：python test_tokenhub.py asr")
    except Exception as e:
        print("[×] 音频下载失败：", repr(e), "；audio_url 已返回但未保存")


def cmd_asr(_args):
    key = api_key("ASR")
    # 2026-12-23 实测：WAND ASR 在当前账号未开后付费；Hy ASR 3.0（/tenlai/asrproxy/hy/...）可用。
    m = model("ASR", "hy-asr-3.0")
    mp3 = ROOT / "tts_test.mp3"
    if not mp3.exists():
        print("[!] 没有 tts_test.mp3：先运行 python test_tokenhub.py tts，或改脚本用现有音频")
        return
    raw = mp3.read_bytes()
    b64 = base64.b64encode(raw).decode("ascii")
    d = call(
        "/tenlai/asrproxy/hy/sentence_recognition",
        key,
        {
            "model": m,
            "source_type": 1,
            "data": b64,
            "data_len": len(raw),
            "voice_encode_format": "mp3",
        },
        timeout=180,
    )
    if not d:
        return
    try:
        text = d["output"]["text"]
        print("model =", m)
        print("识别文本 =", text)
        print("[✓] ASR 可调用")
    except Exception:
        print("返回：", json.dumps(d, ensure_ascii=False)[:1000])


def cmd_vision(args):
    key = api_key("VISION")
    m = model("VISION", "hy4-flash")
    if not args.image:
        print("[!] 用法：python test_tokenhub.py vision 药盒.jpg")
        return
    img = Path(args.image)
    if not img.exists():
        print("[×] 图片不存在：", img)
        return
    mime = mimetypes.guess_type(str(img))[0] or "image/jpeg"
    b64 = base64.b64encode(img.read_bytes()).decode("ascii")
    data_url = f"data:{mime};base64,{b64}"
    d = call(
        "/chat/completions",
        key,
        {
            "model": m,
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {
                            "type": "text",
                            "text": "请识别图片中药盒/标签上的药名、规格、用法用量，只返回 JSON："
                            '{"name":"","spec":"","usage":""}；看不清的字段写 null，不要猜测。',
                        },
                        {"type": "image_url", "image_url": {"url": data_url}},
                    ],
                }
            ],
            "max_tokens": 512,
            "temperature": 0,
        },
        timeout=180,
    )
    if not d:
        return
    try:
        ch = d["choices"][0]
        print("model =", m)
        print("content =", ch["message"].get("content"))
        if ch["message"].get("reasoning_content"):
            print("reasoning =", repr(ch["message"]["reasoning_content"])[:200])
        print("[✓] 视觉模型可调用（结果必须人工核对；不能自动定剂量）")
    except Exception:
        print("返回：", json.dumps(d, ensure_ascii=False)[:1000])


def main():
    p = argparse.ArgumentParser(description="TokenHub 最小验证脚本")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("lang", help="测试语言模型")
    sub.add_parser("tts", help="测试语音合成，生成 tts_test.mp3")
    sub.add_parser("asr", help="测试语音识别（用 tts_test.mp3 或修改脚本）")
    v = sub.add_parser("vision", help="测试视觉模型（图片理解/读标签）")
    v.add_argument("image", nargs="?", help="药盒/标签图片路径")
    args = p.parse_args()
    {
        "lang": cmd_lang,
        "tts": cmd_tts,
        "asr": cmd_asr,
        "vision": cmd_vision,
    }[args.cmd](args)


if __name__ == "__main__":
    main()
