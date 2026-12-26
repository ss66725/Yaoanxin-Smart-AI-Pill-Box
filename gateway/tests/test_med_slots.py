"""药品仓位字段（slot）与仓位命名（/api/slot_names）的接口/迁移测试。"""

from __future__ import annotations

import sqlite3

import db


def _mk_med(c, **overrides):
    body = {"name": "测试药", "spec": "10mg", "usage": "每日一次", "times": ["08:00"]}
    body.update(overrides)
    r = c.post("/api/medicines", json=body)
    assert r.status_code == 201, r.text
    return r.json()["item"]


def test_medicine_slot_default_and_crud(client):
    first = _mk_med(client)
    assert first["slot"] == 1
    second = _mk_med(client, name="测试药2", slot=3, times=["20:30"])
    assert second["slot"] == 3

    items = client.get("/api/medicines?user_id=1").json()["items"]
    assert {m["id"]: m["slot"] for m in items}[second["id"]] == 3

    # PATCH 可以编辑名称/规格/用法/多时间/仓位
    r = client.patch(
        f"/api/medicines/{second['id']}",
        json={
            "user_id": 1,
            "name": "测试药改名",
            "spec": "20mg",
            "usage": "饭后服用",
            "times": ["08：00", "20：30"],
            "slot": 2,
        },
    )
    assert r.status_code == 200, r.text
    item = r.json()["item"]
    assert item["name"] == "测试药改名"
    assert item["times"] == ["08:00", "20:30"]
    assert item["slot"] == 2


def test_medicine_slot_validation(client):
    for bad in (0, 4, "bad", 1.5):
        r = client.post("/api/medicines", json={"name": "bad", "slot": bad})
        assert r.status_code in (400, 422), (bad, r.status_code, r.text)
    med = _mk_med(client)
    for bad in (0, 4, "bad", 1.5):
        r = client.patch(f"/api/medicines/{med['id']}", json={"slot": bad})
        assert r.status_code in (400, 422), (bad, r.status_code, r.text)
    # 非法 PATCH 不应改动原仓位
    assert client.get("/api/medicines?user_id=1").json()["items"][0]["slot"] == 1


def test_slot_names_defaults_and_update(client):
    r = client.get("/api/slot_names")
    assert r.status_code == 200
    assert r.json() == {
        "ok": True,
        "items": [
            {"slot": 1, "name": "左仓"},
            {"slot": 2, "name": "中仓"},
            {"slot": 3, "name": "右仓"},
        ],
    }
    # dashboard 也带默认名称
    assert client.get("/api/dashboard?user_id=1").json()["slot_names"][1]["name"] == "中仓"

    r = client.put(
        "/api/slot_names",
        json={
            "items": [
                {"slot": 1, "name": " 降压药 "},
                {"slot": 2, "name": "维生素"},
                {"slot": 3, "name": "胃药"},
            ]
        },
    )
    assert r.status_code == 200, r.text
    assert [i["name"] for i in r.json()["items"]] == ["降压药", "维生素", "胃药"]
    assert client.get("/api/slot_names").json()["items"][2]["name"] == "胃药"
    assert client.get("/api/dashboard?user_id=1").json()["slot_names"][0]["name"] == "降压药"


def test_slot_names_validation(client):
    cases = [
        {"items": []},
        {"items": [{"slot": 1, "name": "A"}]},
        {"items": [{"slot": 1, "name": "A"}, {"slot": 1, "name": "B"}, {"slot": 2, "name": "C"}]},
        {"items": [{"slot": 1, "name": ""}, {"slot": 2, "name": "B"}, {"slot": 3, "name": "C"}]},
        {"items": [{"slot": 1, "name": "A" * 21}, {"slot": 2, "name": "B"}, {"slot": 3, "name": "C"}]},
        {"items": [{"slot": 0, "name": "A"}, {"slot": 2, "name": "B"}, {"slot": 3, "name": "C"}]},
    ]
    for body in cases:
        r = client.put("/api/slot_names", json=body)
        assert r.status_code in (400, 422), (body, r.status_code, r.text)
    # 失败不能覆盖默认名
    assert client.get("/api/slot_names").json()["items"][0]["name"] == "左仓"


def test_old_db_migrates_slot_and_slot_names(tmp_path):
    """旧库没有 medicines.slot / slot_names：init_db 应补列并把旧药归 1 号仓。"""
    path = tmp_path / "old-medbox.db"
    con = sqlite3.connect(str(path))
    con.executescript(
        """
        CREATE TABLE medicines (
            id         INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id    INTEGER NOT NULL DEFAULT 1,
            name       TEXT    NOT NULL,
            spec       TEXT    NOT NULL DEFAULT '',
            usage      TEXT    NOT NULL DEFAULT '',
            times      TEXT    NOT NULL DEFAULT '[]',
            active     INTEGER NOT NULL DEFAULT 1,
            deleted_at TEXT,
            created_at TEXT    NOT NULL
        );
        INSERT INTO medicines (user_id, name, spec, usage, times, active, created_at)
        VALUES (1, '旧药', '5mg', '旧用法', '["08:00"]', 1, '2026-12-20T08:00:00+08:00');
        """
    )
    con.commit()
    con.close()

    db.init_db(path, seed_demo=False, mock_device=True)
    items = db.list_medicines(path, user_id=1)
    assert len(items) == 1 and items[0]["name"] == "旧药" and items[0]["slot"] == 1
    assert db.get_slot_names(path) == {1: "左仓", 2: "中仓", 3: "右仓"}
    # 再次 init 幂等，不改名称
    db.set_slot_names(path, {1: "A仓", 2: "B仓", 3: "C仓"})
    db.init_db(path, seed_demo=False, mock_device=True)
    assert db.get_slot_names(path) == {1: "A仓", 2: "B仓", 3: "C仓"}
