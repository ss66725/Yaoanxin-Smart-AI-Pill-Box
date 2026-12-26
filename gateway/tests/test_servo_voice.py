"""舵机开/关（以及开盖）时的喇叭语音播报：文案 + 入队 remind 音频命令。"""

from __future__ import annotations

import json
import sqlite3
import time

import app as gateway_app


def _speech_rows(db_path, reason: str) -> list[dict]:
    con = sqlite3.connect(str(db_path))
    con.row_factory = sqlite3.Row
    try:
        rows = con.execute(
            "SELECT id, cmd, reason, status, payload FROM commands WHERE reason = ? ORDER BY id",
            (reason,),
        ).fetchall()
    finally:
        con.close()
    return [{**dict(r), "payload": json.loads(r["payload"] or "{}")} for r in rows]


def _next_command(c, timeout: float = 5.0) -> dict | None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        got = c.get("/api/device/command?device_id=medbox-01").json()
        if got.get("cmd") != "none":
            return got
        time.sleep(0.05)
    return None


def test_build_servo_voice_text_open_close_and_invalid():
    assert gateway_app.build_servo_voice_text(1, "open") == "左仓已打开。"
    assert gateway_app.build_servo_voice_text(2, "close") == "中仓已关闭。"
    assert gateway_app.build_servo_voice_text(3, "open") == "右仓已打开。"
    assert gateway_app.build_servo_voice_text(0, "open") == ""
    assert gateway_app.build_servo_voice_text(1, "ajar") == ""
    assert gateway_app.build_servo_voice_text(True, "open") == ""


def test_servo_open_close_enqueues_spoken_announcement(make_config, run_gateway, tmp_path):
    cfg = make_config(
        db_path=tmp_path / "servo_voice.db",
        audio_dir=tmp_path / "servo_audio",
        uploads_dir=tmp_path / "servo_uploads",
        mock_device=False,
        scheduler_enabled=False,
        tokenhub_mock=True,
        servo_voice_enabled=True,
    )
    with run_gateway(cfg) as c:
        # 打开左仓：先下发舵机命令，随后播报「左仓已打开。」
        r = c.post("/api/device/servo", json={"slot": 1, "action": "open"})
        assert r.status_code == 200, r.text
        servo_cmd = _next_command(c)
        assert servo_cmd and servo_cmd["cmd"] == "servo" and servo_cmd["slot"] == 1
        voice = _next_command(c)
        assert voice and voice["cmd"] == "remind" and voice["reminder_id"] is None
        assert voice["audio_url"].startswith("/api/audio/tts_cache_")
        rows = _speech_rows(cfg.db_path, "servo_open")
        assert len(rows) == 1 and rows[0]["payload"]["text"] == "左仓已打开。"
        pcm = c.get(voice["audio_url"])
        assert pcm.status_code == 200 and len(pcm.content) > 0

        # 关闭右仓：播报「右仓已关闭。」
        r = c.post("/api/device/servo", json={"slot": 3, "action": "close"})
        assert r.status_code == 200, r.text
        servo_cmd = _next_command(c)
        assert servo_cmd and servo_cmd["cmd"] == "servo" and servo_cmd["slot"] == 3
        assert servo_cmd["action"] == "close"
        voice = _next_command(c)
        assert voice and voice["cmd"] == "remind"
        rows = _speech_rows(cfg.db_path, "servo_close")
        assert len(rows) == 1 and rows[0]["payload"]["text"] == "右仓已关闭。"

        # 旧版开盖接口：板子会打开三仓，同样播报一句
        r = c.post("/api/device/open", json={})
        assert r.status_code == 200, r.text
        open_cmd = _next_command(c)
        assert open_cmd and open_cmd["cmd"] == "open"
        voice = _next_command(c)
        assert voice and voice["cmd"] == "remind"
        rows = _speech_rows(cfg.db_path, "box_open")
        assert len(rows) == 1 and rows[0]["payload"]["text"] == "药盒盖已打开。"


def test_servo_voice_can_be_disabled(make_config, run_gateway, tmp_path):
    cfg = make_config(
        db_path=tmp_path / "servo_voice_off.db",
        audio_dir=tmp_path / "servo_audio_off",
        uploads_dir=tmp_path / "servo_uploads_off",
        mock_device=False,
        scheduler_enabled=False,
        tokenhub_mock=True,
        servo_voice_enabled=False,
    )
    with run_gateway(cfg) as c:
        c.post("/api/device/servo", json={"slot": 2, "action": "open"})
        assert _next_command(c)["cmd"] == "servo"
        time.sleep(0.3)
        assert c.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}


def test_servo_voice_uses_custom_slot_names(make_config, run_gateway, tmp_path):
    """PUT /api/slot_names 改过的仓位名会进入舵机开/关播报文案。"""
    cfg = make_config(
        db_path=tmp_path / "servo_voice_names.db",
        audio_dir=tmp_path / "servo_audio_names",
        uploads_dir=tmp_path / "servo_uploads_names",
        mock_device=False,
        scheduler_enabled=False,
        tokenhub_mock=True,
        servo_voice_enabled=True,
    )
    with run_gateway(cfg) as c:
        r = c.put(
            "/api/slot_names",
            json={
                "items": [
                    {"slot": 1, "name": "降压药"},
                    {"slot": 2, "name": "维生素"},
                    {"slot": 3, "name": "胃药"},
                ]
            },
        )
        assert r.status_code == 200, r.text
        assert [i["name"] for i in r.json()["items"]] == ["降压药", "维生素", "胃药"]
        assert c.get("/api/slot_names").json()["items"][0]["name"] == "降压药"
        dash = c.get("/api/dashboard?user_id=1").json()
        assert [i["name"] for i in dash["slot_names"]] == ["降压药", "维生素", "胃药"]

        r = c.post("/api/device/servo", json={"slot": 2, "action": "open"})
        assert r.status_code == 200, r.text
        assert _next_command(c)["cmd"] == "servo"
        voice = _next_command(c)
        assert voice and voice["cmd"] == "remind"
        rows = _speech_rows(cfg.db_path, "servo_open")
        assert len(rows) == 1 and rows[0]["payload"]["text"] == "维生素已打开。"
