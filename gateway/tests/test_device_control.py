"""三仓舵机 / 按键确认已服用 / DHT11 环境 / 语音入口（PCM TTS）的接口测试。

全部走 TOKENHUB_MOCK=1（conftest 已统一设置）与临时 SQLite/音频目录：
不联网、不连板子、不写真实库，也不打印任何 .env 内容。
"""
from __future__ import annotations

import base64
import json
import struct
import time
from datetime import datetime, timedelta

import httpx
import pytest

import db
import scheduler
import tokenhub
from tokenhub import TokenHubClient, TokenHubConfig, mock_pcm_silence


# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------
def wav_bytes(seconds: float = 0.1, sample_rate: int = 16000) -> bytes:
    """板子会发的 WAV：16kHz / 16-bit / 单声道（内容静音，够 ASR mock 用）。"""
    frames = max(1, int(sample_rate * seconds))
    data = b"\x00\x00" * frames
    header = b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVE"
    header += b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, sample_rate, sample_rate * 2, 2, 16)
    header += b"data" + struct.pack("<I", len(data))
    return header + data


def post_voice(client, data: bytes, filename: str = "ask.wav", content_type: str = "audio/wav"):
    return client.post("/api/device/voice_ask", files={"file": (filename, data, content_type)})


def taken_events(client) -> list[dict]:
    return [item for item in client.get("/api/events").json()["items"] if item["type"] == "taken"]


def legacy_gateway(make_config, run_gateway, tmp_path, **overrides):
    """mock 设备循环关掉的网关：命令队列谁领取就完全可控（不会有 mock 抢单）。"""
    params = dict(
        mock_device=False,
        db_path=tmp_path / "queue" / "q.db",
        audio_dir=tmp_path / "queue" / "audio",
        web_dir=tmp_path / "queue" / "web",
    )
    params.update(overrides)
    return run_gateway(make_config(**params))


# ---------------------------------------------------------------------------
# 1. 三仓舵机：入队 → 下发 → 状态上报
# ---------------------------------------------------------------------------
def test_servo_enqueue_then_claim_returns_slot_action_angle(client):
    r = client.post("/api/device/servo", json={"slot": 2, "action": "open"})
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["ok"] is True and isinstance(body["command_id"], int)

    got = client.get("/api/device/command?device_id=medbox-01").json()
    # open 默认 180°；舵机命令额外带 slot/action/angle
    assert got == {"cmd": "servo", "id": body["command_id"], "slot": 2, "action": "open", "angle": 180}
    # 取过一次就 delivered，不会重复下发
    assert client.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}


def test_servo_close_default_angle_and_explicit_angle_priority(client):
    first = client.post("/api/device/servo", json={"slot": 1, "action": "close"}).json()
    second = client.post("/api/device/servo", json={"slot": 3, "action": "open", "angle": 45}).json()
    closed = client.get("/api/device/command").json()
    opened = client.get("/api/device/command").json()
    # close 默认 135°（2026-12-26 用户定）；显式 angle 覆盖 open 的 180° 默认值
    assert closed == {"cmd": "servo", "id": first["command_id"], "slot": 1, "action": "close", "angle": 135}
    assert opened == {"cmd": "servo", "id": second["command_id"], "slot": 3, "action": "open", "angle": 45}


@pytest.mark.parametrize(
    "payload",
    [
        {"slot": 0, "action": "open"},
        {"slot": 4, "action": "open"},
        {"slot": 1, "action": "ajar"},
        {"slot": 1, "action": ""},
        {"slot": 1, "action": "open", "angle": 181},
        {"slot": 1, "action": "close", "angle": -1},
    ],
)
def test_servo_invalid_payload_is_400_and_enqueues_nothing(client, payload):
    r = client.post("/api/device/servo", json=payload)
    assert r.status_code == 400, r.text
    assert r.json()["ok"] is False
    assert client.get("/api/device/command").json() == {"cmd": "none", "id": None}


def test_device_command_legacy_open_response_unchanged(make_config, run_gateway, tmp_path):
    with legacy_gateway(make_config, run_gateway, tmp_path) as c:
        cmd_id = c.post("/api/device/open", json={}).json()["command_id"]
        got = c.get("/api/device/command?device_id=medbox-01").json()
        assert got == {"cmd": "open", "id": cmd_id}
        assert set(got) == {"cmd", "id"}  # 严格不变：不多带 slot/action/angle
        assert c.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}


def test_servo_command_with_broken_payload_falls_back_to_close(client):
    """payload 缺失/损坏时下发“合盖 90°”，避免板子拿到 None 乱转。"""
    cfg = client.gateway_config
    db.add_command(cfg.db_path, device_id=cfg.device_id, cmd="servo", payload=None)
    got = client.get("/api/device/command").json()
    assert got["cmd"] == "servo" and got["slot"] == 1
    assert got["action"] == "close" and got["angle"] == 135


def test_mock_loop_does_not_swallow_servo_command(client):
    """mock 设备循环只领 open；舵机命令必须留在队列里等真机/调试接口领取。"""
    command_id = client.post("/api/device/servo", json={"slot": 2, "action": "open", "angle": 60}).json()["command_id"]
    time.sleep(0.4)  # 测试配置下 mock 每 0.02s 轮询一次，已跑了很多轮
    device = client.get("/api/device/state").json()["device"]
    assert device["lid"] == "closed"  # 没有把舵机命令当成 open
    assert [e for e in client.get("/api/events").json()["items"] if e["type"] == "opened"] == []
    assert client.get("/api/device/command").json() == {
        "cmd": "servo",
        "id": command_id,
        "slot": 2,
        "action": "open",
        "angle": 60,
    }


def test_mock_loop_still_handles_open_alongside_servo(client):
    """舵机命令排在前面时，mock 仍能领到后面的 open（不被挡住）。"""
    client.post("/api/device/servo", json={"slot": 1, "action": "open"})
    client.post("/api/device/open", json={})
    # 给足时间：本机可能同时在跑编译/其它测试，mock 循环会被抢 CPU
    deadline = time.monotonic() + 8.0
    lid = "closed"
    while time.monotonic() < deadline:
        lid = client.get("/api/device/state").json()["device"]["lid"]
        if lid == "open":
            break
        time.sleep(0.03)
    assert lid == "open"
    assert client.get("/api/device/command").json()["cmd"] == "servo"


def test_servo_state_defaults_partial_upsert_and_get(client):
    default = client.get("/api/device/servo_state").json()
    assert default["ok"] is True
    assert default["items"] == [
        {"slot": 1, "state": "closed", "angle": 135, "updated_at": None},
        {"slot": 2, "state": "closed", "angle": 135, "updated_at": None},
        {"slot": 3, "state": "closed", "angle": 135, "updated_at": None},
    ]

    # 部分上报：只动中仓
    r = client.post("/api/device/servo_state", json={"states": [{"slot": 2, "state": "open", "angle": 45}]})
    assert r.json() == {"ok": True}
    items = {item["slot"]: item for item in client.get("/api/device/servo_state").json()["items"]}
    assert items[2]["state"] == "open" and items[2]["angle"] == 45 and items[2]["updated_at"]
    assert items[1] == {"slot": 1, "state": "closed", "angle": 135, "updated_at": None}
    assert items[3]["updated_at"] is None

    # 再报一次覆盖同仓；省略 angle 时按状态取默认角度
    assert client.post("/api/device/servo_state", json={"states": [{"slot": 2, "state": "closed"}]}).json() == {"ok": True}
    assert client.post(
        "/api/device/servo_state", json={"states": [{"slot": 3, "state": "open", "angle": 120}]}
    ).json() == {"ok": True}
    items = {item["slot"]: item for item in client.get("/api/device/servo_state").json()["items"]}
    assert items[2]["state"] == "closed" and items[2]["angle"] == 135
    assert items[3]["state"] == "open" and items[3]["angle"] == 120

    # 一次性上报多仓
    body = {"states": [{"slot": 1, "state": "open", "angle": 90}, {"slot": 2, "state": "open", "angle": 90}]}
    assert client.post("/api/device/servo_state", json=body).json() == {"ok": True}
    items = {item["slot"]: item for item in client.get("/api/device/servo_state").json()["items"]}
    assert items[1]["angle"] == 90 and items[2]["angle"] == 90


@pytest.mark.parametrize(
    "payload",
    [
        {"states": []},
        {"states": [{"slot": 4, "state": "open"}]},
        {"states": [{"slot": 1, "state": "open"}, {"slot": 1, "state": "closed"}]},
        {"states": [{"slot": 1, "state": "ajar"}]},
        {"states": [{"slot": 1, "state": "open", "angle": 181}]},
        {"states": [{"slot": 2, "state": "closed", "angle": -1}]},
    ],
)
def test_servo_state_invalid_payload_is_400(client, payload):
    r = client.post("/api/device/servo_state", json=payload)
    assert r.status_code == 400, r.text
    assert r.json()["ok"] is False


def test_dashboard_has_servo_states_and_keeps_legacy_keys(client):
    dash = client.get("/api/dashboard").json()
    for key in (
        "device",
        "medicines_count",
        "next",
        "today_events",
        "due_reminders",
        "last_face_checkin",
        "face_checkins",
        "servo_states",
        "environment",
        "environment_alerts",
    ):
        assert key in dash, key
    assert [item["slot"] for item in dash["servo_states"]] == [1, 2, 3]
    assert all(item["state"] == "closed" for item in dash["servo_states"])

    client.post("/api/device/servo_state", json={"states": [{"slot": 1, "state": "open", "angle": 88}]})
    dash = client.get("/api/dashboard").json()
    assert dash["servo_states"][0]["state"] == "open"
    assert dash["servo_states"][0]["angle"] == 88
    assert dash["servo_states"][1]["state"] == "closed"


# ---------------------------------------------------------------------------
# 2. 按键确认已服用（单用户）
# ---------------------------------------------------------------------------
def test_confirm_taken_with_explicit_medicine(client):
    med = client.post("/api/medicines", json={"name": "阿司匹林", "times": ["08:00"]}).json()["item"]
    r = client.post("/api/device/confirm_taken", json={"device_id": "medbox-01", "medicine_id": med["id"]})
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["ok"] is True
    assert body["medicine_id"] == med["id"] and body["medicine_name"] == "阿司匹林"
    assert body["item"]["type"] == "taken" and body["item"]["medicine_id"] == med["id"]
    assert body["item"]["scheduled_at"] is None
    assert "阿司匹林" in body["message"]
    assert [e["id"] for e in taken_events(client)] == [body["item"]["id"]]


def test_confirm_taken_uses_earliest_due_reminder_and_acks_it(client):
    cfg = client.gateway_config
    morning = db.add_medicine(cfg.db_path, name="早上药", times=["09:00"])
    evening = db.add_medicine(cfg.db_path, name="晚上药", times=["20:00"])
    base = datetime.now().astimezone().replace(hour=9, minute=0, second=30, microsecond=0)
    tts = lambda text: {"ok": True, "audio": b"x"}  # noqa: E731
    store = lambda audio: "/api/audio/x.mp3"  # noqa: E731
    text_builder = lambda med: f"该吃药了，{med['name']}。"  # noqa: E731
    first = scheduler.run_due_reminders(
        cfg.db_path, tts=tts, store_audio=store, text_builder=text_builder, now=base
    )
    second = scheduler.run_due_reminders(
        cfg.db_path, tts=tts, store_audio=store, text_builder=text_builder, now=base.replace(hour=20)
    )
    assert [item["medicine_id"] for item in first] == [morning["id"]]
    assert [item["medicine_id"] for item in second] == [evening["id"]]

    r = client.post("/api/device/confirm_taken", json={"face_id": 1})
    assert r.status_code == 200, r.text
    body = r.json()
    # 当天最早的一条 pending 提醒：09:00 的早上药，并带上它的 scheduled_for
    assert body["medicine_id"] == morning["id"]
    assert body["medicine_name"] == "早上药"
    assert body["item"]["scheduled_at"] == first[0]["scheduled_for"]
    # 该提醒已 ack（防重复），晚上那条仍然待办
    due = client.get("/api/dashboard").json()["due_reminders"]
    assert [item["medicine_id"] for item in due] == [evening["id"]]


def test_confirm_taken_falls_back_to_next_dose(client):
    now = datetime.now().replace(second=0, microsecond=0)
    when = (now + timedelta(minutes=30)).strftime("%H:%M")
    med = client.post("/api/medicines", json={"name": "下一份药", "times": [when]}).json()["item"]
    r = client.post("/api/device/confirm_taken", json={})
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["medicine_id"] == med["id"] and body["medicine_name"] == "下一份药"
    assert body["item"]["scheduled_at"] is None  # 来自 next 药，没有计划时间


def test_confirm_taken_without_any_medicine_is_404(client):
    r = client.post("/api/device/confirm_taken", json={})
    assert r.status_code == 404
    assert r.json()["ok"] is False
    assert "没有可确认的药品" in r.json()["error"]
    assert taken_events(client) == []


def test_confirm_taken_rejects_unknown_medicine(client):
    r = client.post("/api/device/confirm_taken", json={"medicine_id": 999})
    assert r.status_code == 404
    assert "药品不存在" in r.json()["error"]


def test_confirm_taken_single_user_only(client):
    r = client.post("/api/device/confirm_taken", json={"face_id": 2})
    assert r.status_code == 400
    assert r.json()["error"] == "当前仅支持单用户 face_id=1，多用户映射待实现"
    # 设备按键的 user_id 只能取“默认 1”或 DEVICE_USER_ID 配置映射到的用药人；
    # 其它 user_id 仍由接口拒绝，避免板子误写到无关用户。
    r = client.post("/api/device/confirm_taken", json={"user_id": 2})
    assert r.status_code == 400 and "设备映射" in r.json()["error"]
    assert taken_events(client) == []


def test_confirm_taken_request_id_is_idempotent(client):
    med = client.post("/api/medicines", json={"name": "阿司匹林", "times": ["08:00"]}).json()["item"]
    body = {"device_id": "medbox-01", "medicine_id": med["id"], "request_id": "req-abc-1"}
    first = client.post("/api/device/confirm_taken", json=body)
    second = client.post("/api/device/confirm_taken", json=body)
    assert first.status_code == 200 and second.status_code == 200
    assert first.json() == second.json()  # 重复请求回放首次结果
    assert len(taken_events(client)) == 1  # 没有重复写事件

    # 药被删掉之后重放同一个 request_id：仍然回放首次结果，而不是 404
    client.delete(f"/api/medicines/{med['id']}")
    replay = client.post("/api/device/confirm_taken", json=body)
    assert replay.status_code == 200 and replay.json() == first.json()

    # 换一个 request_id 才算新请求（换一颗药，避免命中已删除的药）
    other_med = client.post("/api/medicines", json={"name": "维生素C", "times": ["09:00"]}).json()["item"]
    other = client.post(
        "/api/device/confirm_taken",
        json={"device_id": "medbox-01", "medicine_id": other_med["id"], "request_id": "req-abc-2"},
    )
    assert other.status_code == 200
    assert other.json()["item"]["id"] != first.json()["item"]["id"]
    assert len(taken_events(client)) == 2


def test_confirm_taken_without_request_id_always_writes(client):
    med = client.post("/api/medicines", json={"name": "维生素C", "times": ["08:00"]}).json()["item"]
    for _ in range(2):
        assert client.post("/api/device/confirm_taken", json={"medicine_id": med["id"]}).status_code == 200
    assert len(taken_events(client)) == 2


# ---------------------------------------------------------------------------
# 3. DHT11 环境阈值
# ---------------------------------------------------------------------------
def test_environment_normal_reading(client):
    r = client.post("/api/device/environment", json={"device_id": "medbox-01", "temp_c": 22.5, "humidity_pct": 50})
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["ok"] is True and body["alert"] is False and body["newly_alert"] is False
    assert body["reasons"] == []
    assert body["thresholds"] == {
        "temp_min_c": 2.0,
        "temp_max_c": 30.0,
        "humidity_min_pct": 20.0,
        "humidity_max_pct": 70.0,
    }
    assert body["latest"]["temp_c"] == 22.5 and body["latest"]["humidity_pct"] == 50.0
    assert body["latest"]["created_at"]

    got = client.get("/api/device/environment").json()
    assert got["ok"] is True and got["latest"]["temp_c"] == 22.5
    assert got["alerts"] == []
    assert got["thresholds"]["temp_max_c"] == 30.0


def test_environment_alert_only_once_then_recovered(client):
    first = client.post("/api/device/environment", json={"temp_c": 35.0, "humidity_pct": 50.0}).json()
    assert first["alert"] is True and first["newly_alert"] is True
    assert any("温度偏高" in reason for reason in first["reasons"])

    # 持续偏高：不再重复写告警（避免每 2 秒刷屏）
    again = client.post("/api/device/environment", json={"temp_c": 36.0, "humidity_pct": 50.0}).json()
    assert again["alert"] is True and again["newly_alert"] is False
    alerts = client.get("/api/device/environment").json()["alerts"]
    assert [item["kind"] for item in alerts] == ["alert"]

    # 恢复正常：写一条 recovered
    back = client.post("/api/device/environment", json={"temp_c": 22.0, "humidity_pct": 50.0}).json()
    assert back["alert"] is False and back["newly_alert"] is False
    alerts = client.get("/api/device/environment").json()["alerts"]
    assert [item["kind"] for item in alerts] == ["recovered", "alert"]
    assert alerts[0]["message"] == "环境已恢复正常"

    # 一直正常：不重复写 recovered
    client.post("/api/device/environment", json={"temp_c": 21.0, "humidity_pct": 48.0})
    assert [item["kind"] for item in client.get("/api/device/environment").json()["alerts"]] == ["recovered", "alert"]


def test_environment_humidity_alert_and_both_reasons(client):
    body = client.post("/api/device/environment", json={"temp_c": 31.0, "humidity_pct": 85.0}).json()
    assert body["alert"] is True and body["newly_alert"] is True
    joined = " / ".join(body["reasons"])
    assert "温度偏高" in joined and "湿度偏高" in joined
    alert = client.get("/api/device/environment").json()["alerts"][0]
    assert "温度偏高" in alert["message"] and "湿度偏高" in alert["message"]
    assert alert["temp_c"] == 31.0 and alert["humidity_pct"] == 85.0


def test_environment_custom_thresholds(make_config, run_gateway, tmp_path):
    cfg = make_config(
        env_temp_min_c=10.0,
        env_temp_max_c=26.0,
        env_humidity_min_pct=30.0,
        env_humidity_max_pct=60.0,
        db_path=tmp_path / "env" / "e.db",
        audio_dir=tmp_path / "env" / "audio",
        web_dir=tmp_path / "env" / "web",
    )
    with run_gateway(cfg) as c:
        body = c.post("/api/device/environment", json={"temp_c": 27.0, "humidity_pct": 40.0}).json()
        assert body["alert"] is True
        assert body["thresholds"]["temp_max_c"] == 26.0
        assert any("温度偏高" in reason for reason in body["reasons"])
        # 湿度 25% 低于自定义下限 30%
        humid = c.post("/api/device/environment", json={"temp_c": 20.0, "humidity_pct": 25.0}).json()
        assert humid["alert"] is True and any("湿度偏低" in reason for reason in humid["reasons"])


def test_environment_range_validation(client):
    assert client.post("/api/device/environment", json={"temp_c": 81, "humidity_pct": 50}).status_code == 400
    assert client.post("/api/device/environment", json={"temp_c": -41, "humidity_pct": 50}).status_code == 400
    assert client.post("/api/device/environment", json={"temp_c": 20, "humidity_pct": 101}).status_code == 400
    assert client.post("/api/device/environment", json={"temp_c": 20, "humidity_pct": -1}).status_code == 400
    missing = client.post("/api/device/environment", json={"temp_c": 20})
    assert missing.status_code == 400 and "humidity_pct" in missing.json()["error"]
    missing = client.post("/api/device/environment", json={"humidity_pct": 40})
    assert missing.status_code == 400 and "temp_c" in missing.json()["error"]
    # 边界值本身合法
    assert client.post("/api/device/environment", json={"temp_c": -40, "humidity_pct": 0}).status_code == 200
    assert client.post("/api/device/environment", json={"temp_c": 80, "humidity_pct": 100}).status_code == 200


def test_dashboard_environment_and_alerts(client):
    dash = client.get("/api/dashboard").json()
    assert dash["environment"] is None  # 还没上报过
    assert dash["environment_alerts"] == []

    client.post("/api/device/environment", json={"temp_c": 35.0, "humidity_pct": 50.0})
    dash = client.get("/api/dashboard").json()
    env = dash["environment"]
    # 页面直接读扁平字段；接口调用方也能读到 latest/thresholds
    assert env["temp_c"] == 35.0 and env["humidity_pct"] == 50.0
    assert env["alert"] is True and env["updated_at"]
    assert any("温度偏高" in reason for reason in env["reasons"])
    assert env["latest"]["temp_c"] == 35.0
    assert env["thresholds"]["temp_max_c"] == 30.0
    assert [item["kind"] for item in dash["environment_alerts"]] == ["alert"]

    # dashboard 只带最近 5 条（告警/恢复交替，共 6 条迁移记录）
    for _ in range(3):
        client.post("/api/device/environment", json={"temp_c": 36.0, "humidity_pct": 50.0})
        client.post("/api/device/environment", json={"temp_c": 22.0, "humidity_pct": 50.0})
    assert len(client.get("/api/device/environment?limit=20").json()["alerts"]) == 6
    assert len(client.get("/api/dashboard").json()["environment_alerts"]) == 5


# ---------------------------------------------------------------------------
# 4. 语音入口 + PCM TTS
# ---------------------------------------------------------------------------
def test_voice_ask_mock_full_chain_and_pcm_download(client):
    r = post_voice(client, wav_bytes())
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["ok"] is True
    assert body["text"] == tokenhub.MOCK_ASR_TEXT
    assert body["reply"] == tokenhub.MOCK_CHAT_REPLY
    assert body["sample_rate"] == 16000 and body["channels"] == 1 and body["sample_format"] == "s16le"
    assert body["audio_url"].startswith("/api/audio/tts_") and body["audio_url"].endswith(".pcm")

    audio = client.get(body["audio_url"])
    assert audio.status_code == 200
    assert audio.headers["content-type"].split(";")[0] == "audio/L16"
    assert len(audio.content) == 19200  # 0.6s * 16000 * 2 字节 = 合法 16kHz s16le
    assert set(audio.content) == {0}

    # 一问一答各存一条聊天记录（与 /api/chat 一致）
    messages = client.get("/api/chat/messages").json()["items"]
    assert [item["role"] for item in messages] == ["user", "assistant"]
    assert messages[0]["content"] == body["text"] and messages[1]["content"] == body["reply"]


def test_voice_ask_accepts_board_style_upload(client):
    """板子常见形态：filename 没有扩展名，只靠 Content-Type 认 wav。"""
    r = post_voice(client, wav_bytes(), filename="blob", content_type="audio/wav")
    assert r.status_code == 200, r.text
    assert r.json()["ok"] is True


def test_voice_ask_asr_failure_returns_502(client, monkeypatch):
    monkeypatch.setattr(
        client.app.state.tokenhub, "asr", lambda data, ext: {"ok": False, "error": "模拟 ASR 故障"}
    )
    r = post_voice(client, wav_bytes())
    assert r.status_code == 502
    body = r.json()
    assert body["ok"] is False and "ASR" in body["error"] and body["raw"] == ""
    assert client.get("/api/chat/messages").json()["items"] == []


def test_voice_ask_chat_failure_returns_502(client, monkeypatch):
    monkeypatch.setattr(
        client.app.state.tokenhub, "chat", lambda message: {"ok": False, "error": "模拟对话故障"}
    )
    r = post_voice(client, wav_bytes())
    assert r.status_code == 502
    assert r.json()["ok"] is False and "对话" in r.json()["error"]
    assert client.get("/api/chat/messages").json()["items"] == []


def test_voice_ask_tts_failure_returns_502(client, monkeypatch):
    monkeypatch.setattr(
        client.app.state.tokenhub,
        "tts_pcm",
        lambda text, voice_id=None, sample_rate=16000: {"ok": False, "error": "模拟 TTS 故障"},
    )
    r = post_voice(client, wav_bytes())
    assert r.status_code == 502
    body = r.json()
    assert body["ok"] is False and "TTS" in body["error"] and body["raw"] == ""
    assert client.get("/api/chat/messages").json()["items"] == []


def test_voice_ask_empty_asr_text_is_400(client, monkeypatch):
    monkeypatch.setattr(client.app.state.tokenhub, "asr", lambda data, ext: {"ok": True, "text": "   "})
    r = post_voice(client, wav_bytes())
    assert r.status_code == 400 and "没有识别到语音内容" in r.json()["error"]


def test_voice_ask_rejects_bad_upload(client):
    bad = post_voice(client, b"hello", filename="a.txt", content_type="text/plain")
    assert bad.status_code == 400 and "仅支持" in bad.json()["error"]
    empty = post_voice(client, b"", filename="a.wav")
    assert empty.status_code == 400 and "为空" in empty.json()["error"]


def test_audio_endpoint_serves_pcm_and_keeps_name_checks(client):
    url = post_voice(client, wav_bytes()).json()["audio_url"]
    assert client.get(url).status_code == 200
    # 只允许 .mp3 / .pcm + 安全文件名
    assert client.get("/api/audio/note.txt").status_code == 400
    assert client.get("/api/audio/tts_none.PCM").status_code == 400
    assert client.get("/api/audio/tts_missing_0000.pcm").status_code == 404


def test_tts_pcm_mock_is_valid_s16le_silence():
    mock_client = TokenHubClient(TokenHubConfig(mock=True))
    result = mock_client.tts_pcm("你好")
    assert result["ok"] is True and len(result["audio"]) == 19200
    assert set(result["audio"]) == {0}
    assert mock_client.tts_pcm("你好", sample_rate=8000)["audio"] == mock_pcm_silence(8000)
    # 非法采样率回落到 16000
    assert len(mock_client.tts_pcm("你好", sample_rate=12345)["audio"]) == 19200


def test_tts_pcm_real_path_requests_pcm_and_accepts_inline_base64(monkeypatch):
    pcm = b"\x01\x00" * 10
    seen: dict = {}

    def handler(request: httpx.Request) -> httpx.Response:
        seen.update(json.loads(request.content))
        return httpx.Response(200, json={"data": {"audio": base64.b64encode(pcm).decode("ascii")}})

    real_client = httpx.Client

    def factory(*args, **kwargs):
        kwargs.pop("transport", None)
        kwargs["transport"] = httpx.MockTransport(handler)
        return real_client(*args, **kwargs)

    monkeypatch.setattr(tokenhub.httpx, "Client", factory)
    config = TokenHubConfig(
        base_url="https://tokenhub.test/v1",
        api_key="k" * 24,
        tts_key="k" * 24,
        mock=False,
    )
    result = TokenHubClient(config).tts_pcm("该吃药了", 402000, 24000)
    assert result == {"ok": True, "audio": pcm}
    assert seen["output_format"] == "pcm"
    assert seen["audio_setting"] == {"sample_rate": 24000}
    assert seen["voice_setting"]["voice_id"] == 402000
    assert seen["text"] == "该吃药了"


# ---------------------------------------------------------------------------
# 5. 旧库迁移：commands 补 payload 列 + 新表自动补建
# ---------------------------------------------------------------------------
def test_old_database_is_migrated_for_payload_and_new_tables(tmp_path):
    """老库（commands 没有 payload、也没有新表）启动后必须能直接跑新接口。"""
    import sqlite3

    old_db = tmp_path / "old" / "medbox.db"
    old_db.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(old_db)
    conn.executescript(
        "CREATE TABLE commands ("
        "  id INTEGER PRIMARY KEY AUTOINCREMENT,"
        "  device_id TEXT NOT NULL,"
        "  cmd TEXT NOT NULL,"
        "  status TEXT NOT NULL DEFAULT 'pending',"
        "  reason TEXT,"
        "  medicine_id INTEGER,"
        "  created_at TEXT NOT NULL,"
        "  delivered_at TEXT"
        ");"
        "INSERT INTO commands (device_id, cmd, status, created_at) "
        "VALUES ('medbox-01', 'open', 'pending', '2026-01-01T00:00:00+08:00');"
    )
    conn.commit()
    conn.close()

    db.init_db(old_db, seed_demo=False, mock_device=True)

    with db.connection(old_db) as check:
        columns = {row["name"] for row in check.execute("PRAGMA table_info(commands)").fetchall()}
    assert "payload" in columns

    # 旧 open 命令仍在、payload 为 NULL；新舵机命令能带 payload
    claimed = db.claim_next_command(old_db, "medbox-01")
    assert claimed["cmd"] == "open" and claimed["payload"] is None
    servo = db.add_command(old_db, cmd="servo", payload={"slot": 2, "action": "open", "angle": 90})
    assert servo["payload"] == {"slot": 2, "action": "open", "angle": 90}

    # 新表也补建好了（旧库不需要手工建表）
    assert db.list_servo_states(old_db, "medbox-01") == {}
    assert db.upsert_servo_state(old_db, device_id="medbox-01", slot=3, state="open", angle=30)["slot"] == 3
    assert db.add_environment_reading(old_db, device_id="medbox-01", temp_c=21.0, humidity_pct=45.0)["temp_c"] == 21.0
    assert db.get_device_request(old_db, "medbox-01", "nope") is None


def test_environment_limit_is_clamped(client):
    assert client.get("/api/device/environment?limit=0").status_code == 200
    assert client.get("/api/device/environment?limit=999").status_code == 200


def test_environment_readings_are_bounded(tmp_path):
    """设备每 2 秒报一次，读数表必须只留最近 N 条（latest 仍是最新那条）。"""
    db_path = tmp_path / "envkeep" / "k.db"
    db.init_db(db_path, seed_demo=False, mock_device=True)
    for index in range(12):
        db.add_environment_reading(db_path, device_id="medbox-01", temp_c=20 + index, humidity_pct=50, keep=5)
    with db.connection(db_path) as conn:
        total = conn.execute("SELECT COUNT(*) AS n FROM environment_readings").fetchone()["n"]
    assert total == 5
    assert db.get_latest_environment_reading(db_path, "medbox-01")["temp_c"] == 31.0
