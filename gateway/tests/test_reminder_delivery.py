"""到点提醒的喇叭播报命令、超时漏服、按下确认按钮抓摄像头帧。"""

from __future__ import annotations

import json
import sqlite3
import struct
import time
from datetime import datetime

import httpx
import pytest

import app as gateway_app
import db
import scheduler


def _init(make_config, tmp_path, **overrides):
    cfg = make_config(
        db_path=tmp_path / "delivery.db",
        audio_dir=tmp_path / "delivery_audio",
        uploads_dir=tmp_path / "delivery_uploads",
        **overrides,
    )
    db.init_db(cfg.db_path, seed_demo=False, mock_device=False, device_id=cfg.device_id)
    return cfg


def _add_med(db_path, **overrides):
    params = dict(name="晚上药", spec="100mg", usage="饭后服用", times=["08:00"], active=True)
    params.update(overrides)
    return db.add_medicine(db_path, **params)


def test_run_due_reminders_invokes_on_created(make_config, tmp_path):
    cfg = _init(make_config, tmp_path)
    _add_med(cfg.db_path)
    seen: list[dict] = []

    created = scheduler.run_due_reminders(
        cfg.db_path,
        tts=lambda text: {"ok": True, "audio": b"mp3"},
        store_audio=lambda data: "/api/audio/reminder.mp3",
        text_builder=lambda m: "该吃药了，晚上药，饭后服用。",
        now=datetime.fromisoformat("2026-12-26T08:00:05+08:00"),
        on_created=seen.append,
    )
    assert len(created) == 1 and len(seen) == 1
    assert seen[0]["id"] == created[0]["id"] and seen[0]["audio_url"] == "/api/audio/reminder.mp3"


def test_overdue_pending_reminder_becomes_missed_once(make_config, tmp_path):
    cfg = _init(make_config, tmp_path)
    med = _add_med(cfg.db_path)
    reminder = db.claim_scheduled_reminder(
        cfg.db_path,
        medicine_id=med["id"],
        scheduled_for="2026-12-26T08:00:00+08:00",
        scheduled_time="08:00",
        text="该吃药了，晚上药，饭后服用。",
        created_at="2026-12-26T08:00:05+08:00",
    )
    assert reminder is not None

    # 未超宽限：不算漏服
    assert scheduler.run_overdue_check(
        cfg.db_path, now=datetime.fromisoformat("2026-12-26T08:00:30+08:00"), grace_seconds=60
    ) == []
    # 超过 60 秒仍未确认 → 写 missed 事件并关闭 pending 提醒
    missed = scheduler.run_overdue_check(
        cfg.db_path, now=datetime.fromisoformat("2026-12-26T08:01:30+08:00"), grace_seconds=60
    )
    assert len(missed) == 1
    assert missed[0]["type"] == "missed" and missed[0]["medicine_id"] == med["id"]
    assert missed[0]["scheduled_at"] == "2026-12-26T08:00:00+08:00"
    assert missed[0]["medicine_name"] == "晚上药"
    assert db.list_due_reminders(cfg.db_path, day="2026-12-26") == []
    # 再次检查不会重复生成
    assert scheduler.run_overdue_check(
        cfg.db_path, now=datetime.fromisoformat("2026-12-26T08:05:00+08:00"), grace_seconds=60
    ) == []
    events = [e for e in db.list_events(cfg.db_path) if e["type"] == "missed"]
    assert len(events) == 1


def test_overdue_acked_reminder_not_marked_missed(make_config, tmp_path):
    cfg = _init(make_config, tmp_path)
    med = _add_med(cfg.db_path)
    reminder = db.claim_scheduled_reminder(
        cfg.db_path,
        medicine_id=med["id"],
        scheduled_for="2026-12-26T08:00:00+08:00",
        scheduled_time="08:00",
        text="该吃药了",
        created_at="2026-12-26T08:00:05+08:00",
    )
    db.ack_scheduled_reminder(cfg.db_path, reminder["id"])
    assert scheduler.run_overdue_check(
        cfg.db_path, now=datetime.fromisoformat("2026-12-26T09:00:00+08:00"), grace_seconds=60
    ) == []
    assert [e for e in db.list_events(cfg.db_path) if e["type"] == "missed"] == []


def test_device_command_serves_remind_command_with_audio(client):
    cfg = client.gateway_config
    cmd = db.add_command(
        cfg.db_path,
        device_id=cfg.device_id,
        cmd="remind",
        reason="scheduled_reminder",
        medicine_id=1,
        payload={"reminder_id": 7, "audio_url": "/api/audio/tts_cache_abc.pcm"},
    )
    got = client.get("/api/device/command?device_id=medbox-01")
    assert got.status_code == 200
    assert got.json() == {
        "cmd": "remind",
        "id": cmd["id"],
        "reminder_id": 7,
        "audio_url": "/api/audio/tts_cache_abc.pcm",
    }
    assert client.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}


def test_confirm_taken_captures_camera_frames_and_serves_latest(client, monkeypatch, tmp_path):
    cfg = client.gateway_config
    med = _add_med(cfg.db_path, name="抓拍测试药")
    frame = b"\x00" * (240 * 240 * 2)

    def fake_get(url, **kwargs):
        return httpx.Response(200, content=frame, request=httpx.Request("GET", url))

    monkeypatch.setattr(gateway_app.httpx, "get", fake_get)
    r = client.post("/api/device/confirm_taken", json={"device_id": "medbox-01", "face_id": 1, "user_id": 1})
    assert r.status_code == 200, r.text
    event_id = r.json()["item"]["id"]
    root = cfg.uploads_dir.parent / "confirm_snapshots" / f"event_{event_id}"
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and not (root / "meta.json").is_file():
        time.sleep(0.05)
    assert (root / "meta.json").is_file(), "按下确认按钮后没有抓拍结果"
    meta = json.loads((root / "meta.json").read_text(encoding="utf-8"))
    assert meta["event_id"] == event_id and meta["medicine_name"] == "抓拍测试药"
    assert [f["offset_ms"] for f in meta["frames"]] == [0, 500, 1000]
    assert all(f["ok"] for f in meta["frames"])
    png = (root / "frame_0_0000ms.png").read_bytes()
    assert png[:8] == b"\x89PNG\r\n\x1a\n"

    latest = client.get("/api/confirm_snapshots/latest").json()
    item = next(x for x in latest["items"] if x["event_id"] == event_id)
    assert item["frames"][0]["url"].startswith(f"/api/confirm_snapshots/{event_id}/frame_")
    img = client.get(item["frames"][0]["url"])
    assert img.status_code == 200 and img.headers["content-type"].startswith("image/png")
    assert img.content[:8] == b"\x89PNG\r\n\x1a\n"
    # 非法文件名不会越界读取
    assert client.get(f"/api/confirm_snapshots/{event_id}/../secret.png").status_code in (400, 404)

    # 事件接口 / dashboard 里也带上这三张抓拍的 URL，App 可直接加载
    ev = next(x for x in client.get("/api/events").json()["items"] if x["id"] == event_id)
    assert [s["offset_ms"] for s in ev["snapshots"]] == [0, 500, 1000]
    assert len(ev["snapshots"]) == 3
    assert ev["snapshots"][0]["url"].startswith(f"/api/confirm_snapshots/{event_id}/frame_")
    dash_ev = next(x for x in client.get("/api/dashboard").json()["today_events"] if x["id"] == event_id)
    assert len(dash_ev["snapshots"]) == 3


def test_confirm_taken_maps_legacy_user1_to_configured_device_user(make_config, tmp_path, run_gateway):
    """板子固定发 user_id=1；DEVICE_USER_ID=2 时必须记到 App 当前用药人（user 2）名下。"""
    cfg = make_config(
        db_path=tmp_path / "map.db",
        audio_dir=tmp_path / "map_audio",
        uploads_dir=tmp_path / "map_uploads",
        device_user_id=2,
        confirm_snapshot_enabled=False,
    )
    db.init_db(cfg.db_path, seed_demo=False, mock_device=False, device_id=cfg.device_id)
    u2 = db.add_user(cfg.db_path, name="谭博文", relation="自己")
    assert u2["id"] == 2
    med = _add_med(cfg.db_path, user_id=2, name="用户二药", times=["23:59"])
    with run_gateway(cfg) as c:
        r = c.post("/api/device/confirm_taken", json={"device_id": "medbox-01", "face_id": 1, "user_id": 1})
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["medicine_id"] == med["id"] and body["medicine_name"] == "用户二药"
        assert body["item"]["user_id"] == 2
        ev2 = [e for e in c.get("/api/events?user_id=2").json()["items"] if e["type"] == "taken"]
        ev1 = [e for e in c.get("/api/events?user_id=1").json()["items"] if e["type"] == "taken"]
        assert len(ev2) == 1 and ev2[0]["medicine_name"] == "用户二药"
        assert ev1 == []
        # 按确认按钮成功后，后台线程会生成“已成功服药”的 PCM 语音命令（mock TTS）。
        import time as _time
        deadline = _time.monotonic() + 3
        def _taken_cmds() -> list[dict]:
            with db.connection(cfg.db_path) as conn:
                rows = conn.execute(
                    "SELECT cmd, reason, payload FROM commands WHERE device_id = ? AND reason = 'taken_confirmed' ORDER BY id",
                    (cfg.device_id,),
                ).fetchall()
            return [{**dict(r), "payload": json.loads(r["payload"] or "{}")} for r in rows]

        cmds: list[dict] = []
        while _time.monotonic() < deadline:
            cmds = _taken_cmds()
            if cmds:
                break
            _time.sleep(0.05)
        assert cmds and cmds[0]["cmd"] == "remind"
        assert str(cmds[0]["payload"].get("audio_url", "")).startswith("/api/audio/tts_cache_")


def test_dashboard_exposes_missed_grace_seconds_for_app_scheduling(client):
    """App v1.4.3 用 dashboard.missed_grace_seconds 安排“漏服自查”系统提醒，必须与调度器一致。"""
    dash = client.get("/api/dashboard").json()
    assert dash["missed_grace_seconds"] == 600


def test_dashboard_missed_grace_seconds_reflects_configured_value(make_config, run_gateway, tmp_path):
    cfg = make_config(
        db_path=tmp_path / "grace60.db",
        audio_dir=tmp_path / "grace60_audio",
        uploads_dir=tmp_path / "grace60_uploads",
        missed_grace_seconds=60,
        mock_device=False,
    )
    with run_gateway(cfg) as c:
        assert c.get("/api/dashboard").json()["missed_grace_seconds"] == 60
