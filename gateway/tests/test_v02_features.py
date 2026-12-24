"""v0.2：多用户、软删除恢复、对话历史、用药小结、中文输入容错。"""
from __future__ import annotations

from datetime import datetime, timedelta

import db
import scheduler


def add_user(client, name="妈妈", relation="母亲"):
    r = client.post("/api/users", json={"name": name, "relation": relation})
    assert r.status_code == 201, r.text
    return r.json()["item"]


def test_users_default_create_update(client):
    r = client.get("/api/users")
    assert r.status_code == 200
    data = r.json()
    assert data["default_user_id"] == 1
    assert data["items"][0]["id"] == 1
    assert data["items"][0]["name"] == "默认用户"

    user = add_user(client)
    assert user["id"] == 2 and user["name"] == "妈妈" and user["relation"] == "母亲"
    r = client.patch("/api/users/2", json={"name": "母亲", "relation": "家人"})
    assert r.status_code == 200 and r.json()["item"]["name"] == "母亲"
    assert client.get("/api/users").json()["items"][1]["name"] == "母亲"
    assert client.post("/api/users", json={"name": "  "}).status_code == 400
    assert client.patch("/api/users/999", json={"name": "x"}).status_code == 404


def test_fullwidth_time_normalized_but_short_time_rejected(client):
    r = client.post(
        "/api/medicines",
        json={"name": "全角时间药", "times": ["08：00", "２０：３０", "8:00"]},
    )
    assert r.status_code == 400
    r = client.post(
        "/api/medicines",
        json={"name": "全角时间药", "times": ["08：00", "２０：３０", "08:00"]},
    )
    assert r.status_code == 201, r.text
    assert r.json()["item"]["times"] == ["08:00", "20:30"]
    # PATCH 同样容错
    med_id = r.json()["item"]["id"]
    r = client.patch(f"/api/medicines/{med_id}", json={"times": ["０９：１５"]})
    assert r.status_code == 200 and r.json()["item"]["times"] == ["09:15"]


def test_soft_delete_restore_keeps_history_and_name(client):
    med = client.post("/api/medicines", json={"name": "阿司匹林", "times": ["08:00"]}).json()["item"]
    mid = med["id"]
    ev = client.post(
        "/api/events", json={"medicine_id": mid, "type": "taken"}
    ).json()["item"]
    assert ev["medicine_name"] == "阿司匹林"

    r = client.delete(f"/api/medicines/{mid}")
    assert r.status_code == 200
    assert r.json() == {"ok": True, "deleted": 1}
    assert client.get("/api/medicines").json()["items"] == []
    deleted = client.get("/api/medicines/deleted").json()["items"]
    assert [m["id"] for m in deleted] == [mid]
    assert deleted[0]["deleted_at"]
    # 删除后事件还在、药名快照还在，但不能再给已删除的药记事件
    events = client.get("/api/events").json()["items"]
    assert events[0]["id"] == ev["id"] and events[0]["medicine_name"] == "阿司匹林"
    assert client.post("/api/events", json={"medicine_id": mid, "type": "taken"}).status_code == 400
    assert client.delete(f"/api/medicines/{mid}").status_code == 404

    r = client.post(f"/api/medicines/{mid}/restore")
    assert r.status_code == 200
    restored = r.json()["item"]
    assert restored["id"] == mid and restored["deleted_at"] is None
    assert [m["id"] for m in client.get("/api/medicines").json()["items"]] == [mid]
    assert client.get("/api/medicines/deleted").json()["items"] == []
    assert client.post(f"/api/medicines/{mid}/restore").status_code == 404


def test_users_are_isolated_for_medicines_events_dashboard(client):
    mom = add_user(client)
    m1 = client.post("/api/medicines", json={"name": "用户1的药", "times": ["08:00"]}).json()["item"]
    m2 = client.post(
        "/api/medicines",
        json={"name": "妈妈的药", "times": ["09:00"], "user_id": mom["id"]},
    ).json()["item"]
    assert m2["user_id"] == mom["id"]
    assert [m["id"] for m in client.get("/api/medicines").json()["items"]] == [m1["id"]]
    assert [m["id"] for m in client.get(f"/api/medicines?user_id={mom['id']}").json()["items"]] == [m2["id"]]

    # 不能改/删/给别人的药记事件
    assert client.patch(f"/api/medicines/{m2['id']}", json={"name": "越权"}).status_code == 404
    assert client.patch(
        f"/api/medicines/{m2['id']}", json={"user_id": mom["id"], "name": "妈妈改名"}
    ).status_code == 200
    assert client.delete(f"/api/medicines/{m2['id']}?user_id=1").status_code == 404
    assert client.post("/api/events", json={"medicine_id": m2["id"], "type": "taken"}).status_code == 400
    assert client.post(
        f"/api/events", json={"medicine_id": m2["id"], "type": "taken", "user_id": mom["id"]}
    ).status_code == 200
    assert client.get("/api/events").json()["items"] == []
    assert len(client.get(f"/api/events?user_id={mom['id']}").json()["items"]) == 1
    d1 = client.get("/api/dashboard").json()
    d2 = client.get(f"/api/dashboard?user_id={mom['id']}").json()
    assert d1["medicines_count"] == 1 and d1["today_events"] == []
    assert d2["medicines_count"] == 1 and len(d2["today_events"]) == 1
    assert d1["next"]["name"] == "用户1的药"
    assert d2["next"]["name"] == "妈妈改名"


def test_chat_history_is_per_user_and_clearable(client):
    mom = add_user(client)
    r = client.post("/api/chat", json={"message": "这个药怎么吃？"})
    assert r.status_code == 200, r.text
    data = r.json()
    assert data["ok"] and "reply" in data
    assert isinstance(data["user_message_id"], int) and isinstance(data["assistant_message_id"], int)
    msgs = client.get("/api/chat/messages").json()["items"]
    assert [m["role"] for m in msgs] == ["user", "assistant"]
    assert msgs[0]["content"] == "这个药怎么吃？"
    assert msgs[1]["content"] == data["reply"]
    assert client.get(f"/api/chat/messages?user_id={mom['id']}").json()["items"] == []
    client.post("/api/chat", json={"message": "妈妈的问题", "user_id": mom["id"]})
    assert len(client.get(f"/api/chat/messages?user_id={mom['id']}").json()["items"]) == 2
    assert len(client.get("/api/chat/messages").json()["items"]) == 2
    assert client.delete(f"/api/chat/messages?user_id={mom['id']}").json()["cleared"] == 2
    assert client.get(f"/api/chat/messages?user_id={mom['id']}").json()["items"] == []
    assert len(client.get("/api/chat/messages").json()["items"]) == 2
    assert client.post("/api/chat", json={"message": "   "}).status_code == 400


def test_summary_per_user_and_rates(client):
    med = client.post("/api/medicines", json={"name": "示例药", "times": ["08:00"]}).json()["item"]
    mid = med["id"]
    for etype in ("taken", "taken", "missed", "reminder", "opened"):
        r = client.post(
            "/api/events",
            json={"medicine_id": mid, "type": etype, "scheduled_at": None},
        )
        assert r.status_code == 200, r.text
    mom = add_user(client)
    r = client.get("/api/summary?days=7")
    assert r.status_code == 200, r.text
    summary = r.json()
    assert summary["user"]["id"] == 1 and summary["days"] == 7
    assert summary["since"] == (datetime.now().astimezone().date() - timedelta(days=6)).isoformat()
    assert summary["totals"] == {"taken": 2, "missed": 1, "reminder": 1, "opened": 1}
    assert summary["recorded_count"] == 3
    assert abs(summary["taken_rate"] - 2 / 3) < 0.001
    assert summary["by_medicine"][0]["name"] == "示例药"
    assert summary["by_medicine"][0]["taken"] == 2
    assert len(summary["daily"]) == 7
    assert "不代表医学诊断" in summary["text"]
    assert "不是医疗诊断" in summary["disclaimer"]

    empty = client.get(f"/api/summary?user_id={mom['id']}").json()
    assert empty["recorded_count"] == 0 and empty["taken_rate"] is None
    assert client.get("/api/summary?days=0").status_code == 200
    assert client.get("/api/summary?days=0").json()["days"] == 1
    assert client.get("/api/summary?days=999").json()["days"] == 90
    assert client.get("/api/summary?user_id=999").status_code == 404


def test_open_command_user_attribution_for_mock(client):
    mom = add_user(client)
    r = client.post("/api/device/open", json={"user_id": mom["id"], "reason": "manual"})
    assert r.status_code == 200
    # mock loop 轮询到 open 后写 opened 事件，应归属发起命令的用药人
    import time as _time
    deadline = _time.monotonic() + 3
    events = []
    while _time.monotonic() < deadline:
        events = client.get(f"/api/events?user_id={mom['id']}").json()["items"]
        if any(e["type"] == "opened" for e in events):
            break
        _time.sleep(0.03)
    assert any(e["type"] == "opened" for e in events)
    assert client.get("/api/events").json()["items"] == []


def test_scheduler_generates_reminders_for_all_users(client):
    cfg = client.gateway_config
    mom = add_user(client)
    u1 = db.add_medicine(cfg.db_path, name="用户1的药", times=["09:00"], user_id=1)
    u2 = db.add_medicine(cfg.db_path, name="妈妈的药", times=["09:00"], user_id=mom["id"])
    # Use today's date so the dashboard's "today" window does not make this
    # deterministic scheduler test expire after 2026-12-24.
    now = datetime.now().astimezone().replace(hour=9, minute=0, second=30, microsecond=0)
    created = scheduler.run_due_reminders(
        cfg.db_path,
        tts=lambda text: {"ok": True, "audio": b"x"},
        store_audio=lambda audio: "/api/audio/x.mp3",
        text_builder=lambda med: f"该吃药了，{med['name']}。",
        now=now,
    )
    assert {item["user_id"] for item in created} == {1, mom["id"]}
    assert {item["medicine_id"] for item in created} == {u1["id"], u2["id"]}
    due1 = client.get("/api/dashboard?user_id=1").json()["due_reminders"]
    due2 = client.get(f"/api/dashboard?user_id={mom['id']}").json()["due_reminders"]
    assert [item["name"] for item in due1] == ["用户1的药"]
    assert [item["name"] for item in due2] == ["妈妈的药"]
    ev1 = client.get("/api/events?user_id=1").json()["items"]
    ev2 = client.get(f"/api/events?user_id={mom['id']}").json()["items"]
    assert [e["medicine_name"] for e in ev1] == ["用户1的药"]
    assert [e["medicine_name"] for e in ev2] == ["妈妈的药"]
