"""纯函数单元测试 + TokenHub 真实调用路径的离线测试（httpx.MockTransport 模拟，不访问外网）。

真实调用的 payload 形状来自已实测通过的 test_tokenhub.py，这里只验证网关组装/解析/错误处理是否正确。
"""
from __future__ import annotations

import base64
import json
from datetime import datetime

import httpx
import pytest
from fastapi import HTTPException

import app as gateway_app
import tokenhub
from tokenhub import (
    TokenHubClient,
    TokenHubConfig,
    env_bool,
    load_dotenv,
    parse_vision_json,
)

# 纯占位字符串（不是任何真实服务的 key），用于验证错误文本会脱敏。
SECRET = "dummy-secret-token-for-redaction-test-0123456789"
AUDIO_URL = "https://audio.test/tts/abc.mp3"


def make_config(**overrides) -> TokenHubConfig:
    params = dict(
        base_url="https://tokenhub.test/v1",
        api_key=SECRET,
        lang_key=SECRET,
        vision_key=SECRET,
        asr_key=SECRET,
        tts_key=SECRET,
        mock=False,
    )
    params.update(overrides)
    return TokenHubConfig(**params)


class RecordingTransport:
    def __init__(self, handler):
        self._handler = handler
        self.requests: list[httpx.Request] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        return self._handler(request)


def install_transport(monkeypatch, handler) -> RecordingTransport:
    """把 tokenhub 内部的 httpx.Client 换成走 MockTransport 的客户端（不发真实请求）。"""
    real_client = httpx.Client
    recorder = RecordingTransport(handler)
    transport = httpx.MockTransport(recorder)

    def factory(*args, **kwargs):
        kwargs.pop("transport", None)
        kwargs["transport"] = transport
        return real_client(*args, **kwargs)

    monkeypatch.setattr(tokenhub.httpx, "Client", factory)
    return recorder


def _chat_response(content: str) -> httpx.Response:
    return httpx.Response(200, json={"choices": [{"message": {"content": content}}]})


# ---------------------------------------------------------------------------
# .env / 环境变量读取
# ---------------------------------------------------------------------------
@pytest.mark.parametrize(
    "raw, default, expected",
    [
        ("1", False, True),
        ("true", False, True),
        ("ON", False, True),
        ("yes", False, True),
        ("0", True, False),
        ("false", True, False),
        ("off", True, False),
        ("", True, False),
        ("maybe", True, True),
        (None, True, True),
    ],
)
def test_env_bool(raw, default, expected):
    env = {} if raw is None else {"X": raw}
    assert env_bool("X", default, env) is expected


def test_load_dotenv_parses_without_overriding(tmp_path):
    env_file = tmp_path / ".env"
    env_file.write_text(
        "# comment\nA=1\nB = \"two words\"\nC='single'\nD=\nEXISTING=from-file\nBAD LINE\n=novalue\n1BAD=x\n",
        encoding="utf-8",
    )
    env = {"EXISTING": "keep-me"}
    loaded = load_dotenv(env_file, env=env)
    assert env == {"EXISTING": "keep-me", "A": "1", "B": "two words", "C": "single", "D": ""}
    assert loaded == ["A", "B", "C", "D"]
    assert load_dotenv(tmp_path / "missing.env", env=env) == []


def test_tokenhub_config_from_env():
    env = {
        "TOKENHUB_API_KEY": SECRET,
        "TOKENHUB_KEY_TTS": "tts-only-secret-0123456789",
        "TOKENHUB_TTS_VOICE_ID": "123",
        "TOKENHUB_TTS_MODEL": "tts-x",
        "TOKENHUB_LANG_MODEL": "lang-x",
        "TOKENHUB_MOCK": "1",
    }
    cfg = TokenHubConfig.from_env(env)
    assert cfg.api_key == SECRET
    assert cfg.lang_key == cfg.vision_key == cfg.asr_key == SECRET  # 未单独配置时回落到主 key
    assert cfg.tts_key == "tts-only-secret-0123456789"
    assert cfg.tts_voice_id == 123 and cfg.tts_model == "tts-x" and cfg.lang_model == "lang-x"
    assert cfg.base_url == tokenhub.DEFAULT_BASE_URL and cfg.mock is True

    defaults = TokenHubConfig.from_env({})
    assert defaults.mock is False and defaults.tts_key == "" and defaults.tts_voice_id == 402000
    assert defaults.vision_model == "hy4-flash" and defaults.asr_model == "hy-asr-3.0" and defaults.tts_model == "tenlai-tts-v1.0"

    bad_voice = TokenHubConfig.from_env({"TOKENHUB_TTS_VOICE_ID": "not-a-number", "TOKENHUB_BASE_URL": "https://x.test/v1/"})
    assert bad_voice.tts_voice_id == 402000 and bad_voice.base_url == "https://x.test/v1"


def test_config_from_env_overrides(tmp_path):
    cfg = gateway_app.Config.from_env(
        db_path=tmp_path / "x.db",
        seed_demo=False,
        tokenhub_mock=True,
        mock_device=False,
        audio_dir=tmp_path / "a",
        web_dir=tmp_path / "w",
    )
    assert cfg.db_path == tmp_path / "x.db"
    assert cfg.audio_dir == tmp_path / "a" and cfg.web_dir == tmp_path / "w"
    assert cfg.tokenhub.mock is True and cfg.tokenhub_mock is True
    assert cfg.mock_device is False and cfg.seed_demo is False
    assert cfg.device_id == "medbox-01"
    with pytest.raises(TypeError):
        gateway_app.Config.from_env(no_such_field=1)


# ---------------------------------------------------------------------------
# 识药文本解析
# ---------------------------------------------------------------------------
@pytest.mark.parametrize(
    "text, expected",
    [
        (
            '{"name":"阿司匹林肠溶片","spec":"100mg","usage":"每日一次，每次1片"}',
            {"name": "阿司匹林肠溶片", "spec": "100mg", "usage": "每日一次，每次1片"},
        ),
        (
            '```json\n{"name":"药A","spec":null,"usage":null}\n```',
            {"name": "药A", "spec": None, "usage": None},
        ),
        (
            '好的，识别结果如下：\n{"name": "药B", "spec": "50mg", "usage": ""}\n请核对。',
            {"name": "药B", "spec": "50mg", "usage": None},
        ),
        (
            '```\n{"name": 123, "spec": 100, "usage": "饭后"}\n```',
            {"name": "123", "spec": "100", "usage": "饭后"},
        ),
        (
            '说明文字里有 {不是JSON} 干扰，但后面 {"name":"药C","spec":"5mg","usage":"每日两次"} 才是结果',
            {"name": "药C", "spec": "5mg", "usage": "每日两次"},
        ),
        (
            '{"name":"含 } 花括号的药","spec":"1mg","usage":"x"}',
            {"name": "含 } 花括号的药", "spec": "1mg", "usage": "x"},
        ),
        (
            '{"name":"药D","spec":"","usage":"  "}',
            {"name": "药D", "spec": None, "usage": None},
        ),
        (
            '```json\n{"name":"药E","spec":"10mg","usage":"每日三次"}\n```\n以上仅供参考。',
            {"name": "药E", "spec": "10mg", "usage": "每日三次"},
        ),
    ],
)
def test_parse_vision_json_extracts(text, expected):
    assert parse_vision_json(text) == expected


@pytest.mark.parametrize(
    "text",
    [
        "",
        "   ",
        "抱歉，我看不清这张图。",
        '{"foo": "bar"}',
        "```json\n{not valid json}\n```",
        '{"name": "x", "spec": "y", "usage": "z"',
        None,
    ],
)
def test_parse_vision_json_rejects_unparseable(text):
    assert parse_vision_json(text) is None


# ---------------------------------------------------------------------------
# mock 模式：不联网、不发请求
# ---------------------------------------------------------------------------
def test_mock_client_never_touches_network(monkeypatch):
    def boom(*args, **kwargs):
        raise AssertionError("mock 模式不应创建 httpx.Client / 发起网络请求")

    monkeypatch.setattr(tokenhub.httpx, "Client", boom)
    client = TokenHubClient(TokenHubConfig(mock=True))  # 没有 key 也能 mock

    chat = client.chat("你好")
    assert chat == {"ok": True, "reply": tokenhub.MOCK_CHAT_REPLY}

    vision = client.vision(b"img-bytes", "image/jpeg")
    assert vision["ok"] is True
    assert vision["medicine"] == tokenhub.MOCK_VISION_MEDICINE
    assert json.loads(vision["raw"]) == tokenhub.MOCK_VISION_MEDICINE

    assert client.asr(b"aud-bytes", "mp3") == {"ok": True, "text": tokenhub.MOCK_ASR_TEXT}

    tts = client.tts("该吃药了", 402000)
    assert tts["ok"] is True and tts["audio"][:3] == b"ID3" and len(tts["audio"]) > 500


def test_missing_key_fails_fast_without_network(monkeypatch):
    def boom(*args, **kwargs):
        raise AssertionError("没有 key 时不应发起请求")

    monkeypatch.setattr(tokenhub.httpx, "Client", boom)
    client = TokenHubClient(make_config(api_key="", lang_key="", vision_key="", asr_key="", tts_key=""))
    for res in (
        client.chat("hi"),
        client.vision(b"x", "image/jpeg"),
        client.asr(b"x", "mp3"),
        client.tts("hi"),
    ):
        assert res["ok"] is False and "未配置 TokenHub API Key" in res["error"]


def test_redact_hides_secret():
    client = TokenHubClient(make_config())
    text = client.redact(f"upstream error: {SECRET} and again {SECRET}")
    assert SECRET not in text and text.count("***") == 2


# ---------------------------------------------------------------------------
# 真实调用路径（离线 MockTransport）
# ---------------------------------------------------------------------------
def test_chat_real_path(monkeypatch):
    def handler(request: httpx.Request) -> httpx.Response:
        assert request.method == "POST"
        assert str(request.url) == "https://tokenhub.test/v1/chat/completions"
        assert request.headers["authorization"] == f"Bearer {SECRET}"
        body = json.loads(request.content)
        assert body["model"] == "hy4-flash" and body["max_tokens"] >= 256
        assert body["messages"][0]["role"] == "system"
        assert body["messages"][1] == {"role": "user", "content": "头疼吃什么药？"}
        system = body["messages"][0]["content"]
        assert "诊断" in system and "剂量" in system and "医生" in system and "药师" in system
        return _chat_response(" 建议咨询医生或药师。 ")

    recorder = install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config()).chat("头疼吃什么药？")
    assert res == {"ok": True, "reply": "建议咨询医生或药师。"}
    assert len(recorder.requests) == 1


def test_chat_http_error_redacts_key(monkeypatch):
    install_transport(monkeypatch, lambda request: httpx.Response(401, text=f"invalid api key: {SECRET}"))
    res = TokenHubClient(make_config()).chat("hi")
    assert res["ok"] is False
    assert "HTTP 401" in res["error"]
    assert SECRET not in json.dumps(res, ensure_ascii=False)
    assert "***" in res["error"]


def test_chat_timeout_returns_error(monkeypatch):
    def handler(request: httpx.Request) -> httpx.Response:
        raise httpx.ReadTimeout("timed out", request=request)

    install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config()).chat("hi")
    assert res["ok"] is False and "超时" in res["error"]


def test_http_200_error_body_is_detected_and_redacted(monkeypatch):
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(
            200,
            json={"error": {"message": f"bad request for key {SECRET}", "code": "InvalidParameter"}},
        )

    install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config()).chat("hi")
    assert res["ok"] is False and "TokenHub 返回错误" in res["error"]
    assert SECRET not in res["error"] and "***" in res["error"]


def test_chat_empty_content_is_error(monkeypatch):
    install_transport(monkeypatch, lambda request: _chat_response("   "))
    res = TokenHubClient(make_config()).chat("hi")
    assert res["ok"] is False and "空内容" in res["error"]


def test_vision_real_path_sends_data_url_and_parses_fenced_json(monkeypatch):
    image = b"jpeg-bytes"

    def handler(request: httpx.Request) -> httpx.Response:
        assert str(request.url) == "https://tokenhub.test/v1/chat/completions"
        assert request.headers["authorization"] == f"Bearer {SECRET}"
        body = json.loads(request.content)
        assert body["model"] == "hy4-flash" and body["max_tokens"] >= 256 and body["temperature"] == 0
        content = body["messages"][0]["content"]
        assert content[0]["type"] == "text"
        assert "只返回 JSON" in content[0]["text"] and "禁止猜测" in content[0]["text"] and "null" in content[0]["text"]
        assert content[1]["type"] == "image_url"
        expected_url = "data:image/jpeg;base64," + base64.b64encode(image).decode("ascii")
        assert content[1]["image_url"]["url"] == expected_url
        return _chat_response('```json\n{"name":"阿司匹林肠溶片","spec":"100mg","usage":null}\n```')

    recorder = install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config()).vision(image, "image/jpeg")
    assert res["ok"] is True
    assert res["medicine"] == {"name": "阿司匹林肠溶片", "spec": "100mg", "usage": None}
    assert "```json" in res["raw"]
    assert parse_vision_json(res["raw"]) == res["medicine"]
    assert len(recorder.requests) == 1


def test_vision_real_path_unparseable_returns_raw(monkeypatch):
    raw = "抱歉，图片太模糊，无法识别药品信息。"
    install_transport(monkeypatch, lambda request: _chat_response(raw))
    res = TokenHubClient(make_config()).vision(b"x", "image/png")
    assert res["ok"] is False and res["raw"] == raw and "解析" in res["error"]


def test_vision_missing_choices_is_error(monkeypatch):
    install_transport(monkeypatch, lambda request: httpx.Response(200, json={"foo": "bar"}))
    res = TokenHubClient(make_config()).vision(b"x", "image/jpeg")
    assert res["ok"] is False and "choices" in res["error"] and res["raw"] == ""


def test_asr_real_path_payload_and_parse(monkeypatch):
    audio = b"ID3-fake-audio" * 8

    def handler(request: httpx.Request) -> httpx.Response:
        assert str(request.url) == "https://tokenhub.test/v1/tenlai/asrproxy/hy/sentence_recognition"
        assert request.headers["authorization"] == f"Bearer {SECRET}"
        body = json.loads(request.content)
        assert body["model"] == "hy-asr-3.0" and body["source_type"] == 1
        assert body["voice_encode_format"] == "mp3"
        assert body["data_len"] == len(audio)
        assert body["data"] == base64.b64encode(audio).decode("ascii")
        return httpx.Response(200, json={"output": {"text": " 该吃药了，阿司匹林一片。 "}})

    recorder = install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config()).asr(audio, "mp3")
    assert res == {"ok": True, "text": "该吃药了，阿司匹林一片。"}
    assert len(recorder.requests) == 1


def test_asr_bad_response_shape(monkeypatch):
    install_transport(monkeypatch, lambda request: httpx.Response(200, json={"output": {}}))
    res = TokenHubClient(make_config()).asr(b"x", "wav")
    assert res["ok"] is False and "output.text" in res["error"]


def test_tts_real_path_payload_and_download(monkeypatch):
    audio_bytes = b"ID3fake-mp3-audio-payload"
    requests: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requests.append(request)
        if request.method == "POST":
            assert str(request.url) == "https://tokenhub.test/v1/tenlai/ttsproxy/text_to_voice"
            assert request.headers["authorization"] == f"Bearer {SECRET}"
            body = json.loads(request.content)
            assert body["model"] == "tenlai-tts-v1.0" and body["text"] == "该吃药了"
            assert body["voice_setting"] == {"voice_id": 402000, "speed": 1, "volume": 0}
            assert body["audio_setting"] == {"sample_rate": 16000} and body["output_format"] == "mp3"
            return httpx.Response(200, json={"data": {"audio_url": AUDIO_URL}})
        assert request.method == "GET" and str(request.url) == AUDIO_URL
        assert "authorization" not in request.headers  # 下载临时音频链接不带 Key
        return httpx.Response(200, content=audio_bytes)

    install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config()).tts("该吃药了", 402000)
    assert res == {"ok": True, "audio": audio_bytes}
    assert [r.method for r in requests] == ["POST", "GET"]


def test_tts_voice_id_override(monkeypatch):
    seen: dict = {}

    def handler(request: httpx.Request) -> httpx.Response:
        if request.method == "POST":
            seen["voice_id"] = json.loads(request.content)["voice_setting"]["voice_id"]
            return httpx.Response(200, json={"data": {"audio_url": AUDIO_URL}})
        return httpx.Response(200, content=b"mp3-audio")

    install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config(tts_voice_id=402000)).tts("hi", voice_id=12345)
    assert res["ok"] is True and res["audio"] == b"mp3-audio" and seen["voice_id"] == 12345


def test_tts_missing_audio_url(monkeypatch):
    install_transport(monkeypatch, lambda request: httpx.Response(200, json={"data": {}}))
    res = TokenHubClient(make_config()).tts("hi")
    assert res["ok"] is False and "audio_url" in res["error"]


def test_tts_non_http_audio_url_is_rejected(monkeypatch):
    recorder = install_transport(
        monkeypatch, lambda request: httpx.Response(200, json={"data": {"audio_url": "file:///etc/passwd"}})
    )
    res = TokenHubClient(make_config()).tts("hi")
    assert res["ok"] is False and "audio_url" in res["error"]
    assert len(recorder.requests) == 1  # 只有 POST，没有跟进下载


def test_tts_download_failure(monkeypatch):
    def handler(request: httpx.Request) -> httpx.Response:
        if request.method == "POST":
            return httpx.Response(200, json={"data": {"audio_url": "https://audio.test/missing.mp3"}})
        return httpx.Response(404, text="not found")

    install_transport(monkeypatch, handler)
    res = TokenHubClient(make_config()).tts("hi")
    assert res["ok"] is False and "音频下载失败" in res["error"] and "404" in res["error"]


# ---------------------------------------------------------------------------
# 业务纯函数：下次服药 / 提醒文案 / TTS 截断 / 时间校验
# ---------------------------------------------------------------------------
def _med(i: int, name: str, times: list[str], active: bool = True) -> dict:
    return {"id": i, "name": name, "spec": f"{i}mg", "usage": "u", "times": times, "active": active}


def test_compute_next_dose_same_minute_and_tiebreak():
    meds = [
        _med(1, "A", ["08:00", "12:00"]),
        _med(2, "B", ["08:00"]),
        _med(3, "C", ["07:00"], active=False),
        _med(4, "D", []),
    ]
    # 08:00 这一分钟视为“就是现在”，in_minutes=0；并列取 id 小的
    assert gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 8, 0)) == {
        "medicine_id": 1,
        "name": "A",
        "spec": "1mg",
        "usage": "u",
        "time": "08:00",
        "in_minutes": 0,
    }
    assert gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 8, 0, 59))["in_minutes"] == 0

    # 08:00 之前最近的是 08:00（停用的 07:00 不参与）
    n = gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 7, 59, 30))
    assert n["medicine_id"] == 1 and n["time"] == "08:00" and n["in_minutes"] == 1

    # 08:00 之后（秒级仍在 08:00 分钟）→ 12:00
    n = gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 8, 1))
    assert n["medicine_id"] == 1 and n["time"] == "12:00" and n["in_minutes"] == 239

    # 12:00 整分钟 → 12:00；12:01 → 明天 08:00
    n = gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 12, 0, 5))
    assert n["time"] == "12:00" and n["medicine_id"] == 1 and n["in_minutes"] == 0
    assert gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 12, 0, 59))["in_minutes"] == 0

    n = gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 12, 1))
    assert n["medicine_id"] == 1 and n["time"] == "08:00" and n["in_minutes"] == 1199

    # 跨天
    n = gateway_app.compute_next_dose(meds, datetime(2026, 12, 23, 23, 30))
    assert n["time"] == "08:00" and n["in_minutes"] == 510 and n["name"] == "A"


def test_compute_next_dose_none_when_no_active_or_times():
    assert gateway_app.compute_next_dose([], datetime(2026, 12, 23, 8, 0)) is None
    assert gateway_app.compute_next_dose([_med(3, "C", ["07:00"], active=False)], datetime(2026, 12, 23, 8, 0)) is None
    assert gateway_app.compute_next_dose([_med(4, "D", [])], datetime(2026, 12, 23, 8, 0)) is None
    # 非法时间被跳过而不是崩溃
    assert gateway_app.compute_next_dose([{"id": 5, "name": "E", "times": ["bad"], "active": True}], datetime(2026, 12, 23, 8, 0)) is None


def test_build_reminder_text():
    assert gateway_app.build_reminder_text({"name": "示例药", "usage": "请按医嘱"}) == "该吃药了，示例药，请按医嘱。"
    assert gateway_app.build_reminder_text({"name": "示例药", "usage": "请按医嘱。"}) == "该吃药了，示例药，请按医嘱。"
    assert gateway_app.build_reminder_text({"name": "示例药", "usage": ""}) == "该吃药了，示例药。"
    assert gateway_app.build_reminder_text({"name": "示例药", "usage": None}) == "该吃药了，示例药。"
    assert gateway_app.build_reminder_text({"name": " 药 ", "usage": " 饭后 "}) == "该吃药了，药，饭后。"


def test_normalize_tts_text():
    assert gateway_app.normalize_tts_text("  该吃药了\n阿司匹林  ") == "该吃药了 阿司匹林"
    assert gateway_app.normalize_tts_text("吃" * 150) == "吃" * 100
    assert gateway_app.normalize_tts_text("   ") == ""
    assert gateway_app.normalize_tts_text(None) == ""


def test_validate_times():
    assert gateway_app.validate_times(None) == []
    assert gateway_app.validate_times([]) == []
    assert gateway_app.validate_times(["08:00", "08:00", "20:30"]) == ["08:00", "20:30"]
    for bad in (["24:00"], ["08:60"], ["8:00"], ["0800"], ["08:00", "x"], [""], "08:00"):
        with pytest.raises(HTTPException) as excinfo:
            gateway_app.validate_times(bad)
        assert excinfo.value.status_code == 400
