"""到点自动提醒（scheduler）测试：固定/注入时间 + TOKENHUB_MOCK，不发真实请求。

覆盖：时间解析与 due 过滤、配置默认值/下限、同分钟多药生成且不重复、ack 后同分钟不再生成、
第二天可再次生成、TTS 失败仍保留文本提醒和事件、dashboard.due_reminders 只含今天 pending 且按时间升序、
手动 trigger 不占 scheduled_reminders、后台 lifespan 循环端到端（mock 音频可下载）、旧库自动补建新表。
"""
from __future__ import annotations

import logging
import sqlite3
import time
from datetime import datetime, timedelta

from fastapi.testclient import TestClient

import app as gateway_app
import db
import scheduler
from tokenhub import TokenHubClient


def add_med(db_path, **overrides) -> dict:
    params = dict(
        name="示例药",
        spec="100mg",
        usage="请按医嘱",
        times=["08:00"],
        active=True,
    )
    params.update(overrides)
    return db.add_medicine(db_path, **params)


def reminder_text(med: dict) -> str:
    """与网关生成提醒文本的规则一致（复用 app 的纯函数）。"""
    return gateway_app.normalize_tts_text(gateway_app.build_reminder_text(med))


def reminder_rows(db_path) -> list[dict]:
    with db.connection(db_path) as conn:
        return [dict(r) for r in conn.execute("SELECT * FROM scheduled_reminders ORDER BY id").fetchall()]


def event_rows(db_path) -> list[dict]:
    with db.connection(db_path) as conn:
        return [dict(r) for r in conn.execute("SELECT * FROM events ORDER BY id").fetchall()]


def test_scheduler_interval_clamp_and_local_time():
    assert scheduler.clamp_interval_seconds(15) == 15.0
    assert scheduler.clamp_interval_seconds("7.5") == 7.5
    assert scheduler.clamp_interval_seconds(1) == 5.0
    assert scheduler.clamp_interval_seconds(-99) == 5.0
    for bad in (None, "abc", float("nan"), float("inf"), float("-inf")):
        assert scheduler.clamp_interval_seconds(bad) == 15.0

    fixed = datetime(2026, 12, 24, 8, 0, 59, 123456)
    local = scheduler.local_now(fixed)
    assert local.tzinfo is not None
    assert local.replace(tzinfo=None) == fixed  # naive 固定时间按本机本地时区解释，不改墙钟


def test_due_medicines_only_active_matching_current_minute():
    now = datetime(2026, 12, 24, 8, 0, 45)
    meds = [
        {"id": 1, "name": "A", "times": ["08:00", "20:00"], "active": True},
        {"id": 2, "name": "B", "times": ["08:00"], "active": False},
        {"id": 3, "name": "C", "times": ["08:01"], "active": True},
        {"id": 4, "name": "D", "times": ["08:00"], "active": True},
        {"id": 4, "name": "D重复", "times": ["08:00"], "active": True},
        {"id": 5, "name": "E", "times": [], "active": True},
    ]
    assert [m["id"] for m in scheduler.due_medicines(meds, now)] == [1, 4]
    assert scheduler.due_medicines([], now) == []


def test_scheduler_config_from_env_defaults_and_overrides(tmp_path, monkeypatch):
    monkeypatch.delenv("SCHEDULER_ENABLED", raising=False)
    monkeypatch.delenv("SCHEDULER_INTERVAL_SECONDS", raising=False)
    cfg = gateway_app.Config.from_env(
        db_path=tmp_path / "default.db", seed_demo=False, tokenhub_mock=True, mock_device=False
    )
    assert cfg.scheduler_enabled is True
    assert cfg.scheduler_interval_seconds == 15.0

    monkeypatch.setenv("SCHEDULER_ENABLED", "0")
    monkeypatch.setenv("SCHEDULER_INTERVAL_SECONDS", "1")
    cfg2 = gateway_app.Config.from_env(
        db_path=tmp_path / "off.db", seed_demo=False, tokenhub_mock=True, mock_device=False
    )
    assert cfg2.scheduler_enabled is False
    assert cfg2.scheduler_interval_seconds == 5.0  # 最小 5 秒

    clock = lambda: datetime(2026, 1, 2, 3, 4, 5)  # noqa: E731
    cfg3 = gateway_app.Config.from_env(
        db_path=tmp_path / "override.db",
        seed_demo=False,
        tokenhub_mock=True,
        mock_device=False,
        scheduler_enabled=True,
        scheduler_interval_seconds=30,
        scheduler_clock=clock,
    )
    assert cfg3.scheduler_enabled is True and cfg3.scheduler_interval_seconds == 30.0
    assert cfg3.scheduler_clock is clock


def test_run_due_reminders_all_due_then_dedupe_including_acked_and_next_day(make_config, tmp_path):
    cfg = make_config(db_path=tmp_path / "scheduled.db", audio_dir=tmp_path / "audio")
    with TestClient(gateway_app.create_app(cfg)) as c:
        a = add_med(cfg.db_path, name="早药A", usage="饭后服用", times=["08:00", "20:00"])
        b = add_med(cfg.db_path, name="早药B", usage="", times=["08:00"])
        add_med(cfg.db_path, name="停用药", usage="不应提醒", times=["08:00"], active=False)
        add_med(cfg.db_path, name="晚点药", usage="晚一点", times=["08:01"])

        calls = {"tts": 0, "store": 0, "texts": []}

        def fake_tts(text):
            calls["tts"] += 1
            calls["texts"].append(text)
            return {"ok": True, "audio": f"audio-{calls['tts']}".encode()}

        def fake_store(audio):
            calls["store"] += 1
            return f"/api/audio/mock_{calls['store']}.mp3"

        kwargs = dict(tts=fake_tts, store_audio=fake_store, text_builder=reminder_text)
        created = scheduler.run_due_reminders(cfg.db_path, now=datetime(2026, 12, 24, 8, 0, 5), **kwargs)
        assert sorted(r["medicine_id"] for r in created) == sorted([a["id"], b["id"]])
        assert calls["tts"] == 2 and calls["store"] == 2
        by_med = {r["medicine_id"]: r for r in created}
        assert by_med[a["id"]]["text"] == "该吃药了，早药A，饭后服用。"
        assert by_med[b["id"]]["text"] == "该吃药了，早药B。"
        assert all(r["audio_url"] for r in created)

        rows = reminder_rows(cfg.db_path)
        assert len(rows) == 2
        for row in rows:
            assert row["status"] == "pending" and row["audio_url"]
            assert row["scheduled_for"].startswith("2026-12-24T08:00:00")
            assert row["scheduled_time"] == "08:00"
            assert row["created_at"].startswith("2026-12-24T08:00:05")
        events = event_rows(cfg.db_path)
        assert len(events) == 2 and {e["type"] for e in events} == {"reminder"}
        assert {e["medicine_id"] for e in events} == {a["id"], b["id"]}
        assert {e["scheduled_at"] for e in events} == {r["scheduled_for"] for r in rows}

        # 同一分钟再次检查（还没 ack）：不重复行/事件，也不再调 TTS。
        same_minute = scheduler.run_due_reminders(cfg.db_path, now=datetime(2026, 12, 24, 8, 0, 40), **kwargs)
        assert same_minute == []
        assert calls["tts"] == 2 and calls["store"] == 2
        assert len(reminder_rows(cfg.db_path)) == 2 and len(event_rows(cfg.db_path)) == 2

        # ack 一条后，同分钟检查仍然不重复（acked 也占用当天该时段）。
        first_id = rows[0]["id"]
        ack = c.post("/api/reminders/ack", json={"id": first_id})
        assert ack.status_code == 200
        assert ack.json() == {"ok": True, "id": first_id, "status": "acked"}
        after_ack = scheduler.run_due_reminders(cfg.db_path, now=datetime(2026, 12, 24, 8, 0, 55), **kwargs)
        assert after_ack == []
        assert calls["tts"] == 2 and len(event_rows(cfg.db_path)) == 2

        # 第二天 08:00：所有到点药都能再次生成（包括昨天已 ack 的那条对应药品）。
        next_day = scheduler.run_due_reminders(cfg.db_path, now=datetime(2026, 12, 25, 8, 0, 5), **kwargs)
        assert sorted(r["medicine_id"] for r in next_day) == sorted([a["id"], b["id"]])
        assert calls["tts"] == 4 and calls["store"] == 4
        rows2 = reminder_rows(cfg.db_path)
        assert len(rows2) == 4 and len(event_rows(cfg.db_path)) == 4
        assert len([r for r in rows2 if r["scheduled_for"].startswith("2026-12-25T08:00:00")]) == 2
        assert {r["medicine_id"] for r in rows2} == {a["id"], b["id"]}  # 停用药/08:01 药未生成

        # 08:01 的晚点药在自己的分钟才生成，且与 08:00 不冲突。
        later = scheduler.run_due_reminders(cfg.db_path, now=datetime(2026, 12, 25, 8, 1, 0), **kwargs)
        assert len(later) == 1 and later[0]["text"].startswith("该吃药了，晚点药")
        assert calls["tts"] == 5


def test_run_due_reminders_keeps_text_reminder_when_tts_fails(make_config, tmp_path, caplog):
    cfg = make_config(db_path=tmp_path / "fail.db", audio_dir=tmp_path / "fail_audio")
    with TestClient(gateway_app.create_app(cfg)) as c:
        med = add_med(cfg.db_path, name="阿司匹林肠溶片", usage="饭后服用", times=["09:00"])
        stored: list[bytes] = []

        def failing_tts(text):
            return {"ok": False, "error": "mock upstream unavailable"}

        with caplog.at_level(logging.WARNING, logger="medbox.scheduler"):
            created = scheduler.run_due_reminders(
                cfg.db_path,
                tts=failing_tts,
                store_audio=lambda audio: stored.append(audio) or "/api/audio/should_not_exist.mp3",
                text_builder=reminder_text,
                now=datetime(2026, 12, 24, 9, 0, 10),
            )
        assert len(created) == 1 and created[0]["audio_url"] is None
        rows = reminder_rows(cfg.db_path)
        assert len(rows) == 1
        assert rows[0]["status"] == "pending" and rows[0]["audio_url"] is None
        assert rows[0]["text"] == "该吃药了，阿司匹林肠溶片，饭后服用。"
        assert rows[0]["medicine_id"] == med["id"]
        assert stored == []
        events = event_rows(cfg.db_path)
        assert len(events) == 1 and events[0]["type"] == "reminder" and events[0]["medicine_id"] == med["id"]
        assert events[0]["scheduled_at"] == rows[0]["scheduled_for"]
        assert "自动提醒 TTS 失败" in caplog.text and "mock upstream unavailable" in caplog.text

        # 文本提醒仍然占位成功：再次检查不会重复写事件，也不会再尝试 TTS。
        retried_tts: list[str] = []
        again = scheduler.run_due_reminders(
            cfg.db_path,
            tts=lambda text: retried_tts.append(text) or {"ok": True, "audio": b"x"},
            store_audio=lambda audio: "/api/audio/x.mp3",
            text_builder=reminder_text,
            now=datetime(2026, 12, 24, 9, 0, 30),
        )
        assert again == [] and retried_tts == []
        assert len(event_rows(cfg.db_path)) == 1


def test_dashboard_due_reminders_today_pending_sorted_and_ack(client):
    db_path = client.gateway_config.db_path

    def post_med(name: str, times: list[str]) -> dict:
        r = client.post(
            "/api/medicines",
            json={"name": name, "usage": "按医嘱", "times": times, "active": True},
        )
        assert r.status_code == 201
        return r.json()["item"]

    a = post_med("药A", ["08:00", "09:00"])
    b = post_med("药B", ["12:30"])
    c = post_med("药C", ["08:00"])
    today = datetime.now().astimezone().date()

    def iso_at(day, hhmm: str) -> str:
        hour, minute = (int(x) for x in hhmm.split(":"))
        return datetime(day.year, day.month, day.day, hour, minute).astimezone().isoformat(timespec="seconds")

    def claim(med, hhmm, day=today, text=None):
        item = db.claim_scheduled_reminder(
            db_path,
            medicine_id=med["id"],
            scheduled_for=iso_at(day, hhmm),
            scheduled_time=hhmm,
            text=text or f"该吃药了，{med['name']}。",
            created_at=iso_at(today, "07:00"),
        )
        assert item is not None
        return item

    yesterday = claim(a, "08:00", day=today - timedelta(days=1))  # 昨天的 pending 不出现
    early_a = claim(a, "08:00")
    early_c = claim(c, "08:00")
    late_b = claim(b, "12:30")
    acked = claim(a, "09:00")
    assert db.ack_scheduled_reminder(db_path, acked["id"])["status"] == "acked"

    r = client.get("/api/dashboard")
    assert r.status_code == 200
    data = r.json()
    assert [item["id"] for item in data["due_reminders"]] == [early_a["id"], early_c["id"], late_b["id"]]
    for item in data["due_reminders"]:
        for key in ("id", "medicine_id", "name", "scheduled_time", "text", "audio_url", "created_at"):
            assert key in item
    assert [item["name"] for item in data["due_reminders"]] == ["药A", "药C", "药B"]
    assert [item["scheduled_time"] for item in data["due_reminders"]] == ["08:00", "08:00", "12:30"]
    all_ids = {item["id"] for item in data["due_reminders"]}
    assert yesterday["id"] not in all_ids and acked["id"] not in all_ids

    # ack：200 + 从 dashboard 消失；重复 ack 幂等 200；不存在 404；缺 id 422。
    ack_res = client.post("/api/reminders/ack", json={"id": early_a["id"]})
    assert ack_res.status_code == 200
    assert ack_res.json() == {"ok": True, "id": early_a["id"], "status": "acked"}
    acked_row = next(row for row in reminder_rows(db_path) if row["id"] == early_a["id"])
    assert acked_row["status"] == "acked" and acked_row["acked_at"]
    due_after = client.get("/api/dashboard").json()["due_reminders"]
    assert [item["id"] for item in due_after] == [early_c["id"], late_b["id"]]

    again = client.post("/api/reminders/ack", json={"id": early_a["id"]})
    assert again.status_code == 200 and again.json() == ack_res.json()
    again_row = next(row for row in reminder_rows(db_path) if row["id"] == early_a["id"])
    assert again_row["acked_at"] == acked_row["acked_at"]  # 幂等不会覆盖首次确认时间

    missing = client.post("/api/reminders/ack", json={"id": 999999})
    assert missing.status_code == 404 and missing.json() == {"ok": False, "error": "提醒不存在"}
    bad = client.post("/api/reminders/ack", json={})
    assert bad.status_code == 422 and bad.json()["ok"] is False


def test_manual_trigger_still_works_and_does_not_occupy_scheduled_slot(make_config, tmp_path):
    cfg = make_config(db_path=tmp_path / "manual.db", audio_dir=tmp_path / "manual_audio")
    with TestClient(gateway_app.create_app(cfg)) as c:
        med = add_med(cfg.db_path, name="手动药", usage="", times=["10:00"])
        r = c.post("/api/reminders/trigger", json={"medicine_id": med["id"]})
        assert r.status_code == 200
        body = r.json()
        assert body["ok"] is True and body["text"] == "该吃药了，手动药。"
        assert c.get(body["audio_url"]).status_code == 200
        # 手动“模拟提醒”保持原语义：只写 events(type=reminder, scheduled_at=None)，不占 scheduled_reminders。
        assert reminder_rows(cfg.db_path) == []
        manual_events = event_rows(cfg.db_path)
        assert len(manual_events) == 1 and manual_events[0]["scheduled_at"] is None

        # 真正到点时后台逻辑仍会生成一条自动提醒（复用 mock TokenHub TTS 并落到 data/audio）。
        def store(audio: bytes) -> str:
            cfg.audio_dir.mkdir(parents=True, exist_ok=True)
            (cfg.audio_dir / "scheduled_mock.mp3").write_bytes(audio)
            return "/api/audio/scheduled_mock.mp3"

        created = scheduler.run_due_reminders(
            cfg.db_path,
            tts=TokenHubClient(cfg.tokenhub).tts,
            store_audio=store,
            text_builder=reminder_text,
            now=datetime(2026, 12, 24, 10, 0, 1),
        )
        assert len(created) == 1 and created[0]["audio_url"] == "/api/audio/scheduled_mock.mp3"
        assert len(reminder_rows(cfg.db_path)) == 1 and len(event_rows(cfg.db_path)) == 2
        audio = c.get(created[0]["audio_url"])
        assert audio.status_code == 200 and audio.headers["content-type"].startswith("audio/mpeg")
        assert len(audio.content) > 100


def test_background_scheduler_end_to_end_mock_tts_audio_download(make_config, tmp_path, monkeypatch):
    # 固定为“今天 08:00:05”的本地时间，由 Config.scheduler_clock 注入后台循环（不改系统时钟）。
    fixed = datetime.now().astimezone().replace(hour=8, minute=0, second=5, microsecond=0)
    cfg = make_config(
        db_path=tmp_path / "e2e.db",
        audio_dir=tmp_path / "e2e_audio",
        web_dir=tmp_path / "e2e_web",
        mock_device=False,
        scheduler_enabled=True,
        scheduler_interval_seconds=5,
        scheduler_clock=lambda: fixed,
    )
    db.init_db(cfg.db_path, seed_demo=False, mock_device=False, device_id=cfg.device_id)
    med = add_med(cfg.db_path, name="阿司匹林肠溶片", usage="饭后服用", times=["08:00"])
    add_med(cfg.db_path, name="晚点药", usage="", times=["08:01"])  # 不在 08:00 生成

    tts_calls = {"n": 0}
    real_tts = TokenHubClient.tts

    def counting_tts(self, text, voice_id=None):
        tts_calls["n"] += 1
        return real_tts(self, text, voice_id)

    monkeypatch.setattr(TokenHubClient, "tts", counting_tts)

    with TestClient(gateway_app.create_app(cfg)) as c:
        deadline = time.monotonic() + 8.0
        due: list[dict] = []
        while time.monotonic() < deadline:
            due = c.get("/api/dashboard").json().get("due_reminders") or []
            # 调度器先落库待办、再调 TTS 并回填 audio_url；等音频就绪再断言，
            # 否则轮询正好撞上中间状态会偶发把“正在生成音频”误判成失败。
            if due and due[0].get("audio_url"):
                break
            time.sleep(0.1)
        assert len(due) == 1, f"后台调度器未在 8 秒内生成到点提醒：{due}"
        rem = due[0]
        assert rem["medicine_id"] == med["id"] and rem["name"] == "阿司匹林肠溶片"
        assert rem["scheduled_time"] == "08:00"
        assert rem["text"] == "该吃药了，阿司匹林肠溶片，饭后服用。"
        assert rem["status"] == "pending" and rem["audio_url"]
        assert rem["scheduled_for"].startswith(fixed.date().isoformat() + "T08:00:00")
        assert rem["created_at"].startswith(fixed.date().isoformat() + "T08:00:05")
        assert rem["audio_url"].startswith("/api/audio/tts_") and rem["audio_url"].endswith(".mp3")

        # mock TTS 的音频已落盘且 HTTP 可下载（audio/mpeg）。
        audio = c.get(rem["audio_url"])
        assert audio.status_code == 200
        assert audio.headers["content-type"].startswith("audio/mpeg") and len(audio.content) > 100
        assert (cfg.audio_dir / rem["audio_url"].rsplit("/", 1)[-1]).is_file()

        events = [e for e in c.get("/api/events").json()["items"] if e["type"] == "reminder"]
        assert len(events) == 1 and events[0]["medicine_id"] == med["id"]
        assert events[0]["scheduled_at"] == rem["scheduled_for"]
        assert tts_calls["n"] == 1  # 只在到点时调一次 mock TTS

        ack = c.post("/api/reminders/ack", json={"id": rem["id"]})
        assert ack.status_code == 200 and ack.json()["status"] == "acked"
        assert c.get("/api/dashboard").json()["due_reminders"] == []

        # 等后台循环至少再检查 1 次（间隔 5s）：已 ack 的不会重新生成，也不会再调 TTS。
        time.sleep(5.4)
        rows = reminder_rows(cfg.db_path)
        assert len(rows) == 1 and rows[0]["status"] == "acked"
        assert rows[0]["audio_url"] == rem["audio_url"] and rows[0]["acked_at"]
        assert len(event_rows(cfg.db_path)) == 1
        assert tts_calls["n"] == 1
        assert c.get("/api/dashboard").json()["due_reminders"] == []


def test_init_db_creates_scheduled_reminders_on_old_database(tmp_path):
    """旧库（没有新表）启动时自动补建 scheduled_reminders，且既有数据不丢。"""
    old_db = tmp_path / "old.db"
    with sqlite3.connect(old_db) as conn:
        conn.executescript(
            """
            CREATE TABLE medicines (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                spec TEXT NOT NULL DEFAULT '',
                usage TEXT NOT NULL DEFAULT '',
                times TEXT NOT NULL DEFAULT '[]',
                active INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL
            );
            INSERT INTO medicines (name, spec, usage, times, active, created_at)
            VALUES ('旧药', '5mg', '旧用法', '["07:30"]', 1, '2026-12-01T07:00:00+08:00');
            """
        )
    db.init_db(old_db, seed_demo=False, mock_device=True)
    with db.connection(old_db) as conn:
        tables = {row["name"] for row in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        names = [row["name"] for row in conn.execute("SELECT name FROM medicines")]
        indexes = {row["name"] for row in conn.execute("SELECT name FROM sqlite_master WHERE type = 'index'")}
    assert "scheduled_reminders" in tables
    assert "idx_scheduled_reminders_due" in indexes
    assert names == ["旧药"]
    assert db.list_due_reminders(old_db) == []

    # 旧历史数据与新表可共存；第二次 init_db 仍幂等。
    db.init_db(old_db, seed_demo=False, mock_device=True)
    med = db.list_medicines(old_db)[0]
    assert med["name"] == "旧药" and med["times"] == ["07:30"]
