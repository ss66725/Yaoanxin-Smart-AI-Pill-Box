"""网关接口测试（pytest + FastAPI TestClient）。

全部用例：TOKENHUB_MOCK=1 + MOCK_DEVICE mock + 临时 SQLite/音频目录（见 conftest.py），
不访问外网、不调用真实 TokenHub、不读取 .env 里的真实 Key。
"""
from __future__ import annotations

import json
import re
import time
from datetime import datetime, timedelta

MED = {
    "name": "阿司匹林肠溶片",
    "spec": "100mg",
    "usage": "请按医嘱",
    "times": ["08:00", "20:00"],
    "active": True,
}


def add_medicine(client, **overrides):
    body = dict(MED)
    body.update(overrides)
    return client.post("/api/medicines", json=body)


def wait_until(predicate, timeout=3.0, interval=0.02):
    """轮询直到 predicate 为真或超时；返回最后一次结果。"""
    deadline = time.monotonic() + timeout
    value = False
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval)
    return value


# ---------------------------------------------------------------------------
# 1. 健康检查 / 静态页
# ---------------------------------------------------------------------------
def test_health(client):
    r = client.get("/api/health")
    assert r.status_code == 200
    assert r.json() == {"ok": True, "version": "0.2.0", "mock_device": True, "tokenhub_mock": True}
    assert r.headers["content-type"].startswith("application/json")


def test_root_without_web_returns_json_hint(client):
    assert not client.gateway_config.web_dir.exists()
    r = client.get("/")
    assert r.status_code == 200
    data = r.json()
    assert data["ok"] is True
    assert "/api/health" in data["hint"]


def test_root_serves_web_index_and_api_keeps_priority(client):
    cfg = client.gateway_config
    cfg.web_dir.mkdir(parents=True, exist_ok=True)
    (cfg.web_dir / "index.html").write_text(
        "<!doctype html><html><body><h1>AI 药盒</h1></body></html>", encoding="utf-8"
    )
    (cfg.web_dir / "app.js").write_text("console.log('medbox');", encoding="utf-8")

    r = client.get("/")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/html")
    assert "AI 药盒" in r.text

    js = client.get("/app.js")
    assert js.status_code == 200 and "medbox" in js.text

    # /api/* 优先，不被静态路由遮住
    health = client.get("/api/health")
    assert health.status_code == 200 and health.json()["ok"] is True
    nf = client.get("/api/definitely-not-exists")
    assert nf.status_code == 404 and nf.json()["ok"] is False
    nf2 = client.get("/no-such-file.html")
    assert nf2.status_code == 404 and nf2.json()["ok"] is False

    # 不能通过静态路由读到 web 目录之外的文件
    outside = cfg.web_dir.parent / "outside.txt"
    outside.write_text("OUTSIDE-MARKER-TEXT", encoding="utf-8")
    for path in ("/..%2Foutside.txt", "/%2e%2e/outside.txt", "/../outside.txt"):
        rr = client.get(path)
        assert rr.status_code == 404, path
        assert "OUTSIDE-MARKER-TEXT" not in rr.text, path


# ---------------------------------------------------------------------------
# 2. 药品 CRUD
# ---------------------------------------------------------------------------
def test_medicine_list_empty_initially(client):
    r = client.get("/api/medicines")
    assert r.status_code == 200
    assert r.json() == {"ok": True, "items": []}


def test_medicine_crud(client):
    r = add_medicine(client)
    assert r.status_code == 201
    data = r.json()
    assert data["ok"] is True
    item = data["item"]
    assert isinstance(item["id"], int) and item["id"] >= 1
    assert item["name"] == "阿司匹林肠溶片"
    assert item["spec"] == "100mg"
    assert item["usage"] == "请按医嘱"
    assert item["times"] == ["08:00", "20:00"]
    assert item["active"] is True
    datetime.fromisoformat(item["created_at"])  # 合法 ISO 时间
    med_id = item["id"]

    # 空 times 允许；spec/usage 可省略
    r2 = client.post("/api/medicines", json={"name": "维生素C", "times": []})
    assert r2.status_code == 201
    it2 = r2.json()["item"]
    assert it2["times"] == [] and it2["spec"] == "" and it2["usage"] == "" and it2["active"] is True

    # times 去重且保持顺序
    r3 = client.post("/api/medicines", json={"name": "去重药", "times": ["08:00", "08:00", "07:30"]})
    assert r3.status_code == 201
    assert r3.json()["item"]["times"] == ["08:00", "07:30"]

    items = client.get("/api/medicines").json()["items"]
    assert [i["id"] for i in items] == [med_id, it2["id"], r3.json()["item"]["id"]]

    # 删除
    d = client.delete(f"/api/medicines/{med_id}")
    assert d.status_code == 200
    assert d.json() == {"ok": True, "deleted": 1}
    d2 = client.delete(f"/api/medicines/{med_id}")
    assert d2.status_code == 404 and d2.json()["ok"] is False
    ids = [i["id"] for i in client.get("/api/medicines").json()["items"]]
    assert med_id not in ids


def test_medicine_validation_errors(client):
    # 非法时间：必须严格 HH:MM（24 小时制）
    for bad in (["25:00"], ["8:00"], ["08:60"], ["08:00", "24:00"], [800], ["08:00:00"], [None]):
        rr = client.post("/api/medicines", json={"name": "坏时间", "times": bad})
        assert rr.status_code in (400, 422), (bad, rr.status_code)
        body = rr.json()
        assert body["ok"] is False and body["error"]

    # name 必填（空串 / 全空格 / 缺省）
    for payload in ({"name": "", "times": ["08:00"]}, {"name": "   ", "times": ["08:00"]}, {"times": ["08:00"]}):
        rr = client.post("/api/medicines", json=payload)
        assert rr.status_code == 400, payload
        assert rr.json()["ok"] is False

    # 非法 JSON
    rr = client.post("/api/medicines", content=b"not-json", headers={"Content-Type": "application/json"})
    assert rr.status_code == 422 and rr.json()["ok"] is False

    # 校验失败不应写入任何数据
    assert client.get("/api/medicines").json()["items"] == []


def test_events_are_kept_after_medicine_delete(client):
    med = add_medicine(client).json()["item"]
    ev = client.post(
        "/api/events",
        json={"medicine_id": med["id"], "type": "taken", "scheduled_at": "2026-12-24T08:00:00+08:00"},
    ).json()["item"]
    assert client.delete(f"/api/medicines/{med['id']}").json()["deleted"] == 1
    items = client.get("/api/events").json()["items"]
    assert any(i["id"] == ev["id"] and i["medicine_id"] == med["id"] for i in items)


# ---------------------------------------------------------------------------
# 3. Dashboard
# ---------------------------------------------------------------------------
def test_dashboard(client):
    now_min = datetime.now().replace(second=0, microsecond=0)
    near = (now_min + timedelta(minutes=10)).strftime("%H:%M")
    mid = (now_min + timedelta(minutes=30)).strftime("%H:%M")
    soon_inactive = (now_min + timedelta(minutes=5)).strftime("%H:%M")
    past = (now_min - timedelta(minutes=1)).strftime("%H:%M")

    a = add_medicine(client, name="药A", times=[mid]).json()["item"]
    b = add_medicine(client, name="药B", times=[near]).json()["item"]
    c = add_medicine(client, name="停用药C", times=[soon_inactive], active=False).json()["item"]
    d = add_medicine(client, name="药D", times=[past]).json()["item"]

    ev = client.post("/api/events", json={"medicine_id": a["id"], "type": "taken", "scheduled_at": None})
    assert ev.status_code == 200
    ev_item = ev.json()["item"]

    dash = client.get("/api/dashboard")
    assert dash.status_code == 200
    data = dash.json()
    assert data["ok"] is True

    device = data["device"]
    assert device["id"] == "medbox-01"
    assert device["lid"] == "closed"
    assert device["online"] is True
    assert device["mode"] == "mock"
    assert device["last_seen"]

    assert data["medicines_count"] == 4

    nxt = data["next"]
    assert nxt["medicine_id"] == b["id"] and nxt["name"] == "药B" and nxt["time"] == near
    assert nxt["spec"] == "100mg" and nxt["usage"] == "请按医嘱"
    # 允许恰好跨分钟（10 → 9）
    assert nxt["in_minutes"] in (8, 9, 10)

    # 今天的事件包含刚才的 taken
    assert any(
        e["id"] == ev_item["id"] and e["type"] == "taken" and e["medicine_id"] == a["id"]
        for e in data["today_events"]
    )

    # 删掉 B 后：下一个应是 A（+30 分钟），停用的 C（+5 分钟）不参与
    client.delete(f"/api/medicines/{b['id']}")
    nxt2 = client.get("/api/dashboard").json()["next"]
    assert nxt2["medicine_id"] == a["id"] and nxt2["time"] == mid
    assert nxt2["in_minutes"] in (28, 29, 30)

    # 再删掉 A 后：下一个是 D（已过点 → 明天），停用的 C 仍不参与
    client.delete(f"/api/medicines/{a['id']}")
    nxt3 = client.get("/api/dashboard").json()["next"]
    assert nxt3["medicine_id"] == d["id"] and nxt3["time"] == past
    assert nxt3["in_minutes"] in range(1436, 1440)

    # 删掉 C、D → next 为 null；历史事件保留
    for med in (c, d):
        client.delete(f"/api/medicines/{med['id']}")
    data3 = client.get("/api/dashboard").json()
    assert data3["next"] is None
    assert data3["medicines_count"] == 0
    assert any(e["id"] == ev_item["id"] for e in data3["today_events"])


def test_seed_demo_only_on_first_database_creation(make_config, run_gateway, tmp_path):
    db_file = tmp_path / "seed" / "seed.db"
    with run_gateway(make_config(db_path=db_file, seed_demo=True)) as c:
        items = c.get("/api/medicines").json()["items"]
        assert len(items) == 1
        med = items[0]
        assert med["name"] == "示例药" and med["spec"] == "100mg" and med["usage"] == "请按医嘱"
        assert med["times"] == ["08:00"] and med["active"] is True
        assert c.get("/api/dashboard").json()["medicines_count"] == 1
        med_id = med["id"]

    # 重启同一个 DB：不会重复插入示例药
    with run_gateway(make_config(db_path=db_file, seed_demo=True)) as c:
        items = c.get("/api/medicines").json()["items"]
        assert [i["id"] for i in items] == [med_id]
        assert c.delete(f"/api/medicines/{med_id}").json()["deleted"] == 1

    # 删光后重启：不会再次自动塞入示例药
    with run_gateway(make_config(db_path=db_file, seed_demo=True)) as c:
        assert c.get("/api/medicines").json()["items"] == []


# ---------------------------------------------------------------------------
# 4. 视觉识药（mock）
# ---------------------------------------------------------------------------
def test_vision_mock_success_and_file_validation(client):
    r = client.post("/api/vision", files={"file": ("label.jpg", b"\xff\xd8\xff\xe0fake-jpeg", "image/jpeg")})
    assert r.status_code == 200
    data = r.json()
    assert data["ok"] is True
    assert data["need_confirm"] is True
    assert data["medicine"] == {"name": "阿司匹林肠溶片", "spec": "100mg", "usage": "每日一次，每次1片"}
    assert json.loads(data["raw"]) == data["medicine"]

    # 网关不自动写药品库；SAVE_UPLOADS=0 不保存原图
    assert client.get("/api/medicines").json()["items"] == []
    assert not client.gateway_config.uploads_dir.exists()

    # png / webp / 无扩展名（靠 content-type 兜底）都可用
    for fname, ctype in (("label.png", "image/png"), ("label.webp", "image/webp"), ("blob", "image/jpeg")):
        rr = client.post("/api/vision", files={"file": (fname, b"fake-image", ctype)})
        assert rr.status_code == 200, (fname, rr.text)
        assert rr.json()["ok"] is True

    # 类型 / 空文件 / 缺失 / 超限
    bad = client.post("/api/vision", files={"file": ("label.gif", b"GIF89a", "image/gif")})
    assert bad.status_code == 400 and bad.json()["ok"] is False
    bad = client.post("/api/vision", files={"file": ("note.txt", b"hello", "text/plain")})
    assert bad.status_code == 400 and bad.json()["ok"] is False
    empty = client.post("/api/vision", files={"file": ("empty.jpg", b"", "image/jpeg")})
    assert empty.status_code == 400 and empty.json()["ok"] is False
    missing = client.post("/api/vision")
    assert missing.status_code == 422 and missing.json()["ok"] is False
    too_big = client.post(
        "/api/vision",
        files={"file": ("big.jpg", b"x" * (8 * 1024 * 1024 + 1), "image/jpeg")},
    )
    assert too_big.status_code == 413 and too_big.json()["ok"] is False


def test_vision_parse_failure_and_upstream_error_keep_raw(client):
    tokenhub = client.app.state.tokenhub
    tokenhub.vision = lambda data, mime: {
        "ok": False,
        "error": "无法从模型输出中解析出识药 JSON（请重试或手动填写）",
        "raw": "抱歉，这张图片太模糊了。",
    }
    r = client.post("/api/vision", files={"file": ("label.jpg", b"fake", "image/jpeg")})
    assert r.status_code == 502
    body = r.json()
    assert body["ok"] is False and body["raw"] == "抱歉，这张图片太模糊了。" and "解析" in body["error"]

    tokenhub.vision = lambda data, mime: {"ok": False, "error": "TokenHub 请求超时（120 秒）", "raw": ""}
    r2 = client.post("/api/vision", files={"file": ("label.jpg", b"fake", "image/jpeg")})
    assert r2.status_code == 502
    body2 = r2.json()
    assert body2["ok"] is False and body2["raw"] == "" and "超时" in body2["error"]


def test_save_uploads_debug_switch(make_config, run_gateway, tmp_path):
    cfg = make_config(
        db_path=tmp_path / "dbg" / "dbg.db",
        audio_dir=tmp_path / "dbg" / "audio",
        uploads_dir=tmp_path / "dbg" / "uploads",
        web_dir=tmp_path / "dbg" / "web",
        save_uploads=True,
    )
    payload = b"\xff\xd8\xff\xe0debug-jpeg-bytes"
    with run_gateway(cfg) as c:
        r = c.post("/api/vision", files={"file": ("label.jpg", payload, "image/jpeg")})
        assert r.status_code == 200
    saved = [p for p in cfg.uploads_dir.iterdir() if p.is_file()]
    assert len(saved) == 1
    assert saved[0].suffix == ".jpg" and saved[0].read_bytes() == payload


# ---------------------------------------------------------------------------
# 5. TTS / 音频 / 防穿越
# ---------------------------------------------------------------------------
def test_tts_mock_returns_local_audio_and_truncates(client):
    r = client.post("/api/tts", json={"text": "该吃药了", "voice_id": 402000})
    assert r.status_code == 200
    data = r.json()
    assert data["ok"] is True and data["text"] == "该吃药了"
    url = data["audio_url"]
    assert re.match(r"^/api/audio/tts_[A-Za-z0-9_]+\.mp3$", url), url
    name = url.rsplit("/", 1)[-1]
    path = client.gateway_config.audio_dir / name
    assert path.is_file() and path.stat().st_size > 0
    assert path.read_bytes()[:3] == b"ID3"  # mock 用的是真实可播放的静音 MP3

    audio = client.get(url)
    assert audio.status_code == 200
    assert audio.headers["content-type"].startswith("audio/mpeg")
    assert audio.content == path.read_bytes()

    # 超过 100 字符截断
    long_text = "吃" * 150
    r2 = client.post("/api/tts", json={"text": long_text})
    assert r2.status_code == 200
    assert len(r2.json()["text"]) == 100
    assert r2.json()["audio_url"] != url
    assert client.get(r2.json()["audio_url"]).status_code == 200

    # 省略 voice_id 用默认；首尾空白规整
    r3 = client.post("/api/tts", json={"text": "  该吃药了  "})
    assert r3.status_code == 200 and r3.json()["text"] == "该吃药了"

    rr = client.post("/api/tts", json={"text": "   "})
    assert rr.status_code == 400 and rr.json()["ok"] is False
    rr = client.post("/api/tts", json={"text": "该吃药了", "voice_id": "abc"})
    assert rr.status_code == 422 and rr.json()["ok"] is False
    rr = client.post("/api/tts", json={})
    assert rr.status_code == 400 and rr.json()["ok"] is False


def test_tts_failure_returns_502_without_audio_file(client):
    client.app.state.tokenhub.tts = lambda text, voice_id=None: {"ok": False, "error": "TTS 上游错误（模拟）"}
    r = client.post("/api/tts", json={"text": "该吃药了"})
    assert r.status_code == 502
    body = r.json()
    assert body["ok"] is False and "TTS 调用失败" in body["error"] and "模拟" in body["error"]
    assert list(client.gateway_config.audio_dir.iterdir()) == []


def test_audio_path_traversal_is_blocked(client):
    cfg = client.gateway_config
    outside = cfg.audio_dir.parent / "outside.mp3"
    outside.write_bytes(b"OUTSIDE-SECRET-DATA")
    assert client.post("/api/tts", json={"text": "测试"}).status_code == 200

    paths = [
        "/api/audio/..%2Foutside.mp3",
        "/api/audio/%2e%2e%2foutside.mp3",
        "/api/audio/..%5Coutside.mp3",
        "/api/audio/%2e%2e%5coutside.mp3",
        "/api/audio/../outside.mp3",
        "/api/audio/%2Fetc%2Fpasswd",
        "/api/audio/.env",
        "/api/audio/tts_does_not_exist.mp3",
        "/api/audio/....//outside.mp3",
    ]
    for path in paths:
        r = client.get(path)
        assert r.status_code in (400, 404), (path, r.status_code)
        assert b"OUTSIDE-SECRET-DATA" not in r.content, path
        if r.headers.get("content-type", "").startswith("application/json"):
            assert r.json()["ok"] is False, path


# ---------------------------------------------------------------------------
# 6. ASR（mock）
# ---------------------------------------------------------------------------
def test_asr_mock_success_and_validation(client):
    for fname, ctype in (
        ("voice.wav", "audio/wav"),
        ("voice.MP3", "audio/mpeg"),
        ("voice.m4a", "audio/mp4"),
        ("voice.aac", "audio/aac"),
        ("voice.ogg", "audio/ogg"),
        ("voice.bin", "audio/mpeg"),  # 无扩展名/未知扩展名时退回 content-type
    ):
        r = client.post("/api/asr", files={"file": (fname, b"fake-audio-bytes", ctype)})
        assert r.status_code == 200, (fname, r.text)
        assert r.json() == {"ok": True, "text": "该吃药了，阿司匹林一片。"}

    bad = client.post("/api/asr", files={"file": ("note.txt", b"hello", "text/plain")})
    assert bad.status_code == 400 and bad.json()["ok"] is False
    empty = client.post("/api/asr", files={"file": ("empty.wav", b"", "audio/wav")})
    assert empty.status_code == 400 and empty.json()["ok"] is False
    too_big = client.post(
        "/api/asr", files={"file": ("big.wav", b"x" * (3 * 1024 * 1024 + 1), "audio/wav")}
    )
    assert too_big.status_code == 413 and too_big.json()["ok"] is False
    missing = client.post("/api/asr")
    assert missing.status_code == 422 and missing.json()["ok"] is False


# ---------------------------------------------------------------------------
# 7. 对话（P1，mock）
# ---------------------------------------------------------------------------
def test_chat_mock_and_validation(client):
    r = client.post("/api/chat", json={"message": "今天吃了吗？"})
    assert r.status_code == 200
    data = r.json()
    assert data["ok"] is True and isinstance(data["reply"], str) and data["reply"]

    for bad in ({"message": ""}, {"message": "   "}, {}):
        rr = client.post("/api/chat", json=bad)
        assert rr.status_code == 400 and rr.json()["ok"] is False
    rr = client.post("/api/chat", json={"message": "长" * 2001})
    assert rr.status_code == 400 and rr.json()["ok"] is False


# ---------------------------------------------------------------------------
# 8. 设备：mock 自动循环 / 无 mock 的命令队列
# ---------------------------------------------------------------------------
def test_device_mock_open_then_auto_close(client):
    med = add_medicine(client).json()["item"]

    st0 = client.get("/api/device/state")
    assert st0.status_code == 200
    dev = st0.json()["device"]
    assert dev["id"] == "medbox-01" and dev["lid"] == "closed" and dev["online"] is True and dev["mode"] == "mock"

    r = client.post("/api/device/open", json={"reason": "manual", "medicine_id": med["id"]})
    assert r.status_code == 200
    data = r.json()
    assert data["ok"] is True and isinstance(data["command_id"], int)

    # mock 循环每 0.02s 轮询（测试配置），应很快开盖
    assert wait_until(lambda: client.get("/api/device/state").json()["device"]["lid"] == "open", timeout=4.0), (
        "mock 设备应在 4 秒内把盖子打开"
    )
    st_open = client.get("/api/device/state").json()["device"]
    assert st_open["online"] is True and st_open["mode"] == "mock"

    events = client.get("/api/events").json()["items"]
    assert any(e["type"] == "opened" and e["medicine_id"] == med["id"] for e in events)

    # 测试配置 mock_open_seconds=0.25：随后自动合盖
    assert wait_until(lambda: client.get("/api/device/state").json()["device"]["lid"] == "closed", timeout=5.0), (
        "mock 设备应在 MOCK_OPEN_SECONDS 后自动合盖"
    )
    # 命令队列已消费完
    assert client.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}


def test_device_command_queue_without_mock(make_config, run_gateway, tmp_path):
    cfg = make_config(
        mock_device=False,
        db_path=tmp_path / "queue" / "q.db",
        audio_dir=tmp_path / "queue" / "audio",
        web_dir=tmp_path / "queue" / "web",
    )
    with run_gateway(cfg) as c:
        health = c.get("/api/health").json()
        assert health["mock_device"] is False and health["tokenhub_mock"] is True

        st = c.get("/api/device/state").json()["device"]
        assert st["lid"] == "closed" and st["online"] is False and st["mode"] == "device" and st["id"] == "medbox-01"

        # 入队命令，不直接控制硬件；设备未上报前 state 不变
        r = c.post("/api/device/open", json={"reason": "manual", "medicine_id": None})
        assert r.status_code == 200 and r.json()["ok"] is True
        cmd_id = r.json()["command_id"]
        assert c.get("/api/device/state").json()["device"]["lid"] == "closed"

        # 只有目标设备能取到；取一次即 delivered；同一时刻只返回一条
        assert c.get("/api/device/command?device_id=other-box").json() == {"cmd": "none", "id": None}
        assert c.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "open", "id": cmd_id}
        assert c.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}

        # 设备上报开盖 → 状态 open + 记录 opened 事件
        assert c.post("/api/device/state", json={"device_id": "medbox-01", "lid": "open", "online": True}).json() == {"ok": True}
        st = c.get("/api/device/state").json()["device"]
        assert st["lid"] == "open" and st["online"] is True and st["mode"] == "device"
        events = c.get("/api/events").json()["items"]
        opened = [e for e in events if e["type"] == "opened"]
        assert len(opened) == 1

        # 重复上报 open 不重复记事件；online 省略视为 true
        assert c.post("/api/device/state", json={"device_id": "medbox-01", "lid": "open"}).json() == {"ok": True}
        assert len([e for e in c.get("/api/events").json()["items"] if e["type"] == "opened"]) == 1

        # 合盖
        assert c.post("/api/device/state", json={"device_id": "medbox-01", "lid": "closed"}).json() == {"ok": True}
        st = c.get("/api/device/state").json()["device"]
        assert st["lid"] == "closed" and st["online"] is True

        # 非法 lid
        bad = c.post("/api/device/state", json={"device_id": "medbox-01", "lid": "ajar"})
        assert bad.status_code == 400 and bad.json()["ok"] is False

        # 空 body 的 open 也入队（reason 默认 manual），且不直接改变 lid
        r2 = c.post("/api/device/open")
        assert r2.status_code == 200 and r2.json()["ok"] is True
        assert c.get("/api/device/command").json() == {"cmd": "open", "id": r2.json()["command_id"]}
        dash = c.get("/api/dashboard").json()
        assert dash["device"]["mode"] == "device" and dash["device"]["lid"] == "closed"


# ---------------------------------------------------------------------------
# 9. 提醒 / 事件
# ---------------------------------------------------------------------------
def test_reminder_trigger_explicit_medicine(client):
    now_min = datetime.now().replace(second=0, microsecond=0)
    when = (now_min + timedelta(minutes=20)).strftime("%H:%M")
    med = add_medicine(client, name="示例药", times=[when], usage="请按医嘱").json()["item"]

    r = client.post("/api/reminders/trigger", json={"medicine_id": med["id"]})
    assert r.status_code == 200
    data = r.json()
    assert data["ok"] is True
    assert data["medicine"]["id"] == med["id"] and data["medicine"]["name"] == "示例药"
    assert data["text"] == "该吃药了，示例药，请按医嘱。"
    assert re.match(r"^/api/audio/tts_[A-Za-z0-9_]+\.mp3$", data["audio_url"])
    audio = client.get(data["audio_url"])
    assert audio.status_code == 200 and audio.headers["content-type"].startswith("audio/mpeg") and len(audio.content) > 0

    # 写一条 reminder 事件；不自动标记为已服（taken）
    events = client.get("/api/events").json()["items"]
    reminders = [e for e in events if e["type"] == "reminder"]
    assert len(reminders) == 1 and reminders[0]["medicine_id"] == med["id"]
    assert not any(e["type"] == "taken" for e in events)
    dash = client.get("/api/dashboard").json()
    assert any(e["type"] == "reminder" for e in dash["today_events"])

    # 药品本身未被改动
    got = client.get("/api/medicines").json()["items"][0]
    assert got["active"] is True and got["times"] == [when]


def test_reminder_trigger_without_body_uses_next(make_config, run_gateway, tmp_path):
    cfg = make_config(
        db_path=tmp_path / "rem" / "r.db",
        audio_dir=tmp_path / "rem" / "audio",
        web_dir=tmp_path / "rem" / "web",
    )
    with run_gateway(cfg) as c:
        # 没有任何可用药品 → 400
        empty = c.post("/api/reminders/trigger")
        assert empty.status_code == 400 and empty.json()["ok"] is False

        now_min = datetime.now().replace(second=0, microsecond=0)
        soon = (now_min + timedelta(minutes=15)).strftime("%H:%M")
        later = (now_min + timedelta(minutes=45)).strftime("%H:%M")
        add_medicine(c, name="晚点的药", times=[later])
        target = add_medicine(c, name="快到的药", times=[soon], usage="饭后服用").json()["item"]

        # 省略 body / medicine_id → 选 next
        r = c.post("/api/reminders/trigger")
        assert r.status_code == 200
        data = r.json()
        assert data["ok"] is True
        assert data["medicine"]["id"] == target["id"]
        assert data["text"] == "该吃药了，快到的药，饭后服用。"
        assert c.get(data["audio_url"]).status_code == 200
        reminders = [e for e in c.get("/api/events").json()["items"] if e["type"] == "reminder"]
        assert len(reminders) == 1 and reminders[0]["medicine_id"] == target["id"]

        # 显式不存在的药 → 404
        missing = c.post("/api/reminders/trigger", json={"medicine_id": 999999})
        assert missing.status_code == 404 and missing.json()["ok"] is False


def test_reminder_tts_failure_returns_502_without_event(client):
    med = add_medicine(client, name="药X").json()["item"]

    client.app.state.tokenhub.tts = lambda text, voice_id=None: {
        "ok": False,
        "error": "TokenHub 请求超时（120 秒）",
    }
    r = client.post("/api/reminders/trigger", json={"medicine_id": med["id"]})
    assert r.status_code == 502
    body = r.json()
    assert body["ok"] is False and "TTS 调用失败" in body["error"] and "TokenHub 请求超时" in body["error"]
    assert client.get("/api/events").json()["items"] == []


def test_events_api_validation_and_ordering(client):
    med = add_medicine(client).json()["item"]

    r1 = client.post(
        "/api/events",
        json={"medicine_id": med["id"], "type": "taken", "scheduled_at": "2026-12-24T08:00:00+08:00"},
    )
    assert r1.status_code == 200
    e1 = r1.json()["item"]
    assert e1["medicine_id"] == med["id"] and e1["type"] == "taken"
    assert e1["scheduled_at"] == "2026-12-24T08:00:00+08:00" and e1["created_at"]

    r2 = client.post("/api/events", json={"medicine_id": None, "type": "opened"})
    assert r2.status_code == 200 and r2.json()["item"]["scheduled_at"] is None
    e2 = r2.json()["item"]

    r3 = client.post("/api/events", json={"medicine_id": med["id"], "type": "missed"})
    assert r3.status_code == 200
    e3 = r3.json()["item"]

    for bad_type in ("eaten", "", "TAKEN", "taken; drop table"):
        rr = client.post("/api/events", json={"medicine_id": med["id"], "type": bad_type})
        assert rr.status_code == 400 and rr.json()["ok"] is False, bad_type
    rr = client.post("/api/events", json={"medicine_id": 999999, "type": "taken"})
    assert rr.status_code == 400 and rr.json()["ok"] is False
    rr = client.post("/api/events", json={"medicine_id": "abc", "type": "taken"})
    assert rr.status_code == 422 and rr.json()["ok"] is False
    rr = client.post("/api/events", json={})
    assert rr.status_code == 400 and rr.json()["ok"] is False

    # 最新在前；limit 生效
    items = client.get("/api/events?limit=2").json()["items"]
    assert [i["id"] for i in items] == [e3["id"], e2["id"]]
    all_items = client.get("/api/events").json()["items"]
    assert [i["id"] for i in all_items] == sorted([e1["id"], e2["id"], e3["id"]], reverse=True)
    assert len(client.get("/api/events?limit=0").json()["items"]) == 1
    rr = client.get("/api/events?limit=abc")
    assert rr.status_code == 422 and rr.json()["ok"] is False


# ---------------------------------------------------------------------------
# 10. 错误格式 / CORS / 不泄露占位 Key
# ---------------------------------------------------------------------------
def test_error_format_and_cors(client):
    r = client.get("/api/not-exist")
    assert r.status_code == 404
    assert r.json()["ok"] is False and r.json()["error"]

    r = client.put("/api/medicines")
    assert r.status_code == 405 and r.json()["ok"] is False

    origin = "http://192.168.1.50:8080"
    r = client.get("/api/health", headers={"Origin": origin})
    assert r.headers.get("access-control-allow-origin") == "*"
    pre = client.options(
        "/api/medicines",
        headers={
            "Origin": origin,
            "Access-Control-Request-Method": "POST",
            "Access-Control-Request-Headers": "content-type",
        },
    )
    assert pre.status_code in (200, 204)
    assert pre.headers.get("access-control-allow-origin") == "*"


def test_no_key_in_any_response(client, placeholder_key):
    texts = [
        client.get("/api/health").text,
        client.get("/api/dashboard").text,
        client.get("/").text,
    ]
    add_medicine(client)
    texts.append(client.get("/api/medicines").text)
    texts.append(
        client.post("/api/vision", files={"file": ("x.jpg", b"\xff\xd8fake", "image/jpeg")}).text
    )
    texts.append(client.post("/api/tts", json={"text": "该吃药了"}).text)
    texts.append(
        client.post("/api/asr", files={"file": ("x.mp3", b"ID3fake", "audio/mpeg")}).text
    )
    texts.append(client.post("/api/chat", json={"message": "你好"}).text)
    texts.append(client.post("/api/reminders/trigger").text)
    texts.append(client.post("/api/device/open").text)
    texts.append(client.get("/api/events").text)
    texts.append(
        client.post("/api/vision", files={"file": ("x.txt", b"hello", "text/plain")}).text
    )
    texts.append(client.get("/api/audio/nope.mp3").text)
    texts.append(client.get("/api/not-exist").text)
    for text in texts:
        assert placeholder_key not in text


def test_face_checkin_recorded_without_taken_event(client):
    r = client.post(
        "/api/device/checkin",
        json={"device_id": "medbox-01", "face_id": 1, "name": "DEMO USER 1", "similarity": 0.6},
    )
    assert r.status_code == 200
    item = r.json()["item"]
    assert item["device_id"] == "medbox-01"
    assert item["face_id"] == 1 and item["name"] == "DEMO USER 1"
    assert abs(item["similarity"] - 0.6) < 1e-6 and item["created_at"]

    # 人脸打卡独立存储：不会伪造“已服用”的用药事件
    assert client.get("/api/events").json()["items"] == []

    dash = client.get("/api/dashboard").json()
    assert dash["last_face_checkin"]["id"] == item["id"]
    assert dash["face_checkins"][0]["id"] == item["id"]

    r2 = client.post("/api/device/checkin", json={"face_id": 2, "similarity": 0.7})
    assert r2.status_code == 200
    assert r2.json()["item"]["name"] == "ID 2"
    assert r2.json()["item"]["device_id"] == "medbox-01"

    items = client.get("/api/device/checkins?limit=1").json()["items"]
    assert len(items) == 1 and items[0]["face_id"] == 2

    # 其他设备记录不会成为默认设备的最近人脸识别
    r3 = client.post(
        "/api/device/checkin",
        json={"device_id": "medbox-other", "face_id": 3, "name": "OTHER", "similarity": 0.8},
    )
    assert r3.status_code == 200
    dash_again = client.get("/api/dashboard").json()
    assert dash_again["last_face_checkin"]["face_id"] == 2
    other = client.get("/api/device/checkins?device_id=medbox-other").json()["items"]
    assert len(other) == 1 and other[0]["face_id"] == 3


def test_face_checkin_validation(client):
    bad_payloads = [
        {"face_id": 0, "similarity": 0.5},
        {"face_id": 10000, "similarity": 0.5},
        {"face_id": 1, "similarity": -0.1},
        {"face_id": 1, "similarity": 1.1},
        {"face_id": 1, "similarity": 0.5, "name": "x" * 65},
        {"face_id": 1, "similarity": 0.5, "device_id": "d" * 65},
    ]
    for payload in bad_payloads:
        assert client.post("/api/device/checkin", json=payload).status_code == 400
    assert client.post("/api/device/checkin", json={"similarity": 0.5}).status_code == 422
    assert client.get("/api/device/checkins").json()["items"] == []
