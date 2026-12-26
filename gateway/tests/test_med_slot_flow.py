"""到点自动打开药品所在药仓、按下确认按钮自动关闭该药仓（+合并语音播报）。"""

from __future__ import annotations

import json
import sqlite3
import time
from datetime import datetime


def _command_rows(db_path, reason: str | None = None) -> list[dict]:
    con = sqlite3.connect(str(db_path))
    con.row_factory = sqlite3.Row
    try:
        if reason is None:
            rows = con.execute("SELECT * FROM commands ORDER BY id").fetchall()
        else:
            rows = con.execute(
                "SELECT * FROM commands WHERE reason = ? ORDER BY id", (reason,)
            ).fetchall()
    finally:
        con.close()
    out: list[dict] = []
    for row in rows:
        item = dict(row)
        item["payload"] = json.loads(item.get("payload") or "{}")
        out.append(item)
    return out


def _wait_until(predicate, timeout: float = 10.0, interval: float = 0.1):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval)
    return None


def _next_command(c, timeout: float = 6.0) -> dict | None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        got = c.get("/api/device/command?device_id=medbox-01").json()
        if got.get("cmd") != "none":
            return got
        time.sleep(0.08)
    return None


def test_due_opens_slot_and_confirm_button_closes_it(make_config, run_gateway, tmp_path):
    fixed = datetime.now().astimezone().replace(hour=8, minute=0, second=5, microsecond=0)
    cfg = make_config(
        db_path=tmp_path / "slot_flow.db",
        audio_dir=tmp_path / "slot_flow_audio",
        uploads_dir=tmp_path / "slot_flow_uploads",
        mock_device=False,
        scheduler_enabled=True,
        scheduler_interval_seconds=5,
        scheduler_clock=lambda: fixed,
        tokenhub_mock=True,
        servo_auto_enabled=True,
        servo_voice_enabled=False,  # 自动流程不应再单独多发一条“舵机语音”
        confirm_snapshot_enabled=False,
    )
    with run_gateway(cfg) as c:
        # 自定义仓位名也要进到播报文案里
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

        # 把药放进 2 号仓（中仓/维生素），08:00 到点
        med_resp = c.post(
            "/api/medicines",
            json={
                "name": "晚饭后药片",
                "spec": "1粒",
                "usage": "饭后服用",
                "times": ["08:00"],
                "slot": 2,
                "active": True,
            },
        )
        assert med_resp.status_code == 201, med_resp.text
        med = med_resp.json()["item"]
        assert med["slot"] == 2

        # 等到调度器生成到点提醒，并下发“打开 2 号仓”命令 + 合并后的话术
        open_row = _wait_until(lambda: _command_rows(cfg.db_path, "auto_reminder_open"))
        assert open_row, "到点提醒没有自动打开对应药仓"
        cmd1 = _next_command(c)
        assert cmd1 == {"cmd": "servo", "id": open_row[0]["id"], "slot": 2, "action": "open", "angle": 180}
        # 自动流程只入队一条语音（合并“维生素已打开。该吃药了…”），不会多发一条 servo_voice
        speech_rows = _wait_until(lambda: _command_rows(cfg.db_path, "scheduled_reminder"))
        assert speech_rows, "到点提醒没有下发语音"
        assert len(speech_rows) == 1
        assert _command_rows(cfg.db_path, "servo_open") == []
        assert speech_rows[0]["payload"]["text"].startswith("维生素已打开。该吃药了，晚饭后药片")
        cmd2 = _next_command(c)
        assert cmd2["cmd"] == "remind" and cmd2["reminder_id"] == speech_rows[0]["payload"]["reminder_id"]
        assert cmd2["id"] == speech_rows[0]["id"]
        assert speech_rows[0]["payload"]["audio_url"].startswith("/api/audio/tts_cache_")

        # 按下板子按钮（固件固定 user_id=1）→ 关 2 号仓 + “已成功服药…维生素已关闭。”
        confirm = c.post(
            "/api/device/confirm_taken",
            json={"device_id": "medbox-01", "face_id": 1, "user_id": 1},
        )
        assert confirm.status_code == 200, confirm.text
        body = confirm.json()
        assert body["medicine_id"] == med["id"] and body["medicine_name"] == "晚饭后药片"
        # 来自到点提醒：taken 事件带上原计划时间，提醒也被 ack
        assert body["item"]["scheduled_at"] and body["item"]["scheduled_at"].endswith("T08:00:00+08:00")

        close_row = _wait_until(lambda: _command_rows(cfg.db_path, "taken_auto_close"))
        assert close_row, "按下确认按钮没有自动关闭对应药仓"
        assert close_row[0]["payload"] == {"slot": 2, "action": "close", "angle": 135}
        cmd3 = _next_command(c)
        assert cmd3 == {"cmd": "servo", "id": close_row[0]["id"], "slot": 2, "action": "close", "angle": 135}

        taken_speech = _wait_until(lambda: _command_rows(cfg.db_path, "taken_confirmed"))
        assert taken_speech, "确认按钮后没有已服用语音"
        text = taken_speech[0]["payload"]["text"]
        assert "已成功服药，晚饭后药片" in text and "维生素已关闭。" in text
        cmd4 = _next_command(c)
        assert cmd4["cmd"] == "remind" and cmd4["id"] == taken_speech[0]["id"]

        # 只动了 2 号仓：没有任何 1/3 号仓的自动开关命令
        auto_commands = _command_rows(cfg.db_path, "auto_reminder_open") + _command_rows(cfg.db_path, "taken_auto_close")
        assert {x["payload"]["slot"] for x in auto_commands} == {2}
        # 没有误发单独的舵机语音
        assert _command_rows(cfg.db_path, "servo_open") == [] and _command_rows(cfg.db_path, "servo_close") == []


def test_manual_close_still_works_and_auto_can_be_disabled(make_config, run_gateway, tmp_path):
    cfg = make_config(
        db_path=tmp_path / "slot_flow_off.db",
        audio_dir=tmp_path / "slot_flow_off_audio",
        uploads_dir=tmp_path / "slot_flow_off_uploads",
        mock_device=False,
        scheduler_enabled=False,
        tokenhub_mock=True,
        servo_auto_enabled=False,
        servo_voice_enabled=False,
        confirm_snapshot_enabled=False,
    )
    with run_gateway(cfg) as c:
        med = c.post(
            "/api/medicines",
            json={"name": "关闭自动联动测试药", "times": ["23:59"], "slot": 3, "active": True},
        ).json()["item"]
        assert med["slot"] == 3
        confirm = c.post("/api/device/confirm_taken", json={"device_id": "medbox-01", "face_id": 1, "user_id": 1})
        assert confirm.status_code == 200, confirm.text
        time.sleep(0.6)
        assert _command_rows(cfg.db_path, "taken_auto_close") == []
        speech = _wait_until(lambda: _command_rows(cfg.db_path, "taken_confirmed"))
        assert speech and "已关闭" not in speech[0]["payload"]["text"]
        assert _next_command(c)["cmd"] == "remind"
        assert c.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}


def test_confirm_after_missed_grace_closes_the_slot_that_was_left_open(make_config, run_gateway, tmp_path):
    """超过宽限期（提醒已被记漏服）后再按按钮：除了所选药的仓位，还关掉仍处于 open 的药仓。"""
    import db as gateway_db

    cfg = make_config(
        db_path=tmp_path / "slot_late.db",
        audio_dir=tmp_path / "slot_late_audio",
        uploads_dir=tmp_path / "slot_late_uploads",
        mock_device=False,
        scheduler_enabled=False,
        tokenhub_mock=True,
        servo_auto_enabled=True,
        servo_voice_enabled=False,
        confirm_snapshot_enabled=False,
    )
    with run_gateway(cfg) as c:
        med = c.post(
            "/api/medicines",
            json={"name": "晚到确认药", "times": ["23:59"], "slot": 1, "active": True},
        ).json()["item"]
        # 模拟刚才到点自动开过 2 号仓，之后超时被记为漏服（提醒已 acked，没有 pending）
        gateway_db.add_command(
            cfg.db_path,
            device_id=cfg.device_id,
            user_id=1,
            cmd="servo",
            reason="auto_reminder_open",
            medicine_id=999,
            payload={"slot": 2, "action": "open", "angle": 180},
        )
        r = c.post("/api/device/confirm_taken", json={"device_id": "medbox-01", "face_id": 1, "user_id": 1})
        assert r.status_code == 200, r.text
        assert r.json()["medicine_id"] == med["id"]
        rows = _wait_until(lambda: len(_command_rows(cfg.db_path, "taken_auto_close")) >= 2 and _command_rows(cfg.db_path, "taken_auto_close"))
        assert rows, "超过宽限期后按按钮没有关闭仍开着的药仓"
        assert [x["payload"]["slot"] for x in rows] == [1, 2]
        assert all(x["payload"]["action"] == "close" and x["payload"]["angle"] == 135 for x in rows)
        speech = _wait_until(lambda: _command_rows(cfg.db_path, "taken_confirmed"))
        assert speech and "左仓、中仓已关闭。" in speech[0]["payload"]["text"]
