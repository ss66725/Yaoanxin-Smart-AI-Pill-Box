"""语音提速（常用话术快路 + TTS PCM 缓存）的测试。全部使用 mock，不联网。"""

from __future__ import annotations

import struct

import pytest

import tokenhub
import voice_fastpath


def wav_bytes(seconds: float = 0.1, sample_rate: int = 16000) -> bytes:
    frames = max(1, int(sample_rate * seconds))
    data = b"\x00\x00" * frames
    header = b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVE"
    header += b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, sample_rate, sample_rate * 2, 2, 16)
    header += b"data" + struct.pack("<I", len(data))
    return header + data


def post_voice(client, data: bytes, **kwargs):
    return client.post(
        "/api/device/voice_ask",
        files={"file": ("ask.wav", data, "audio/wav")},
        **kwargs,
    )


def test_fastpath_reply_for_common_phrases():
    replies = voice_fastpath.FAST_REPLIES
    assert len(replies) == 4
    assert voice_fastpath.reply_for("你好！") == replies[0]
    assert voice_fastpath.reply_for(" 你好， ") == replies[0]
    assert voice_fastpath.reply_for("您好！") == replies[0]
    assert voice_fastpath.reply_for("你是谁？") == replies[1]
    assert voice_fastpath.reply_for("你能做什么") == replies[1]
    assert voice_fastpath.reply_for("谢谢！") == replies[2]
    assert voice_fastpath.reply_for("再见。") == replies[3]


def test_fastpath_does_not_hijack_real_questions():
    # 带具体问题的「你好…」不能当寒暄拦下来
    assert voice_fastpath.reply_for("你好，你知道我是谁吗？") is None
    assert voice_fastpath.reply_for("我该吃什么药") is None
    assert voice_fastpath.reply_for("今天吃药了吗") is None
    assert voice_fastpath.reply_for("") is None
    assert voice_fastpath.reply_for("   ") is None
    # 现有 mock ASR 的固定文本不能被快路命中（保证原有失败路径测试仍走 chat）
    assert voice_fastpath.reply_for(tokenhub.MOCK_ASR_TEXT) is None


def test_voice_ask_fastpath_skips_chat_and_reuses_cached_pcm(client, monkeypatch):
    hub = client.app.state.tokenhub
    monkeypatch.setattr(hub, "asr", lambda data, ext: {"ok": True, "text": "你好！"})
    calls = {"chat": 0, "tts": 0}

    def should_not_chat(*args, **kwargs):
        calls["chat"] += 1
        raise AssertionError("fast path must not call chat")

    monkeypatch.setattr(hub, "chat", should_not_chat)
    original_tts = hub.tts_pcm

    def counting_tts(text, voice_id=None, sample_rate=16000):
        calls["tts"] += 1
        return original_tts(text, voice_id, sample_rate)

    monkeypatch.setattr(hub, "tts_pcm", counting_tts)

    first = post_voice(client, wav_bytes())
    assert first.status_code == 200, first.text
    body = first.json()
    assert body["ok"] is True and body["text"] == "你好！"
    assert body["reply"] == voice_fastpath.FAST_REPLIES[0]
    assert calls == {"chat": 0, "tts": 1}
    assert body["audio_url"].startswith("/api/audio/tts_cache_")

    second = post_voice(client, wav_bytes())
    assert second.status_code == 200, second.text
    assert second.json()["audio_url"] == body["audio_url"]
    assert second.json()["reply"] == body["reply"]
    assert calls == {"chat": 0, "tts": 1}  # 第二次命中缓存，不再调 TTS

    audio = client.get(body["audio_url"])
    assert audio.status_code == 200 and len(audio.content) > 0

    messages = client.get("/api/chat/messages").json()["items"]
    assert [m["source"] for m in messages] == ["voice", "voice", "voice", "voice"]
    assert [m["role"] for m in messages] == ["user", "assistant", "user", "assistant"]
    assert messages[0]["content"] == "你好！" and messages[1]["content"] == body["reply"]


def test_voice_ask_llm_reply_pcm_cached(client, monkeypatch):
    hub = client.app.state.tokenhub
    monkeypatch.setattr(hub, "asr", lambda data, ext: {"ok": True, "text": "我该吃什么药"})
    calls = {"chat": 0, "tts": 0}
    original_chat = hub.chat
    original_tts = hub.tts_pcm

    def counting_chat(message):
        calls["chat"] += 1
        return original_chat(message)

    def counting_tts(text, voice_id=None, sample_rate=16000):
        calls["tts"] += 1
        return original_tts(text, voice_id, sample_rate)

    monkeypatch.setattr(hub, "chat", counting_chat)
    monkeypatch.setattr(hub, "tts_pcm", counting_tts)

    first = post_voice(client, wav_bytes())
    assert first.status_code == 200, first.text
    body = first.json()
    assert body["reply"] == tokenhub.MOCK_CHAT_REPLY
    assert calls == {"chat": 1, "tts": 1}

    second = post_voice(client, wav_bytes())
    assert second.status_code == 200, second.text
    assert second.json()["audio_url"] == body["audio_url"]
    assert calls == {"chat": 2, "tts": 1}  # 未命中快路照常 chat；同一回复文本 PCM 只合成一次


def test_chat_request_disables_deep_thinking_and_keeps_short_reply(monkeypatch):
    """hy4-flash 默认 deep thinking：语音要低延迟，请求里必须带 thinking disabled。"""
    import json

    import httpx

    import tokenhub as th

    seen: dict = {}

    def handler(request: httpx.Request) -> httpx.Response:
        seen.update(json.loads(request.content))
        return httpx.Response(200, json={"choices": [{"message": {"content": "好的，按时吃药。"}}]})

    real_client = httpx.Client

    def factory(*args, **kwargs):
        kwargs.pop("transport", None)
        kwargs["transport"] = httpx.MockTransport(handler)
        return real_client(*args, **kwargs)

    monkeypatch.setattr(th.httpx, "Client", factory)
    cfg = th.TokenHubConfig(
        base_url="https://tokenhub.test/v1", api_key="k" * 24, lang_key="k" * 24, mock=False
    )
    res = th.TokenHubClient(cfg).chat("你好")
    assert res == {"ok": True, "reply": "好的，按时吃药。"}
    assert seen["thinking"] == {"type": "disabled"}
    assert seen["max_tokens"] >= 256 and seen["max_tokens"] <= 512
