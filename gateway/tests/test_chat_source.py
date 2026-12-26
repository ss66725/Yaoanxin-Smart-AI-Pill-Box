"""聊天来源（source）：旧库迁移、/api/chat 文字=text、voice_ask 板载语音=voice、归属 user_id。

全部走 TOKENHUB_MOCK=1 与临时库：不联网、不调用真实 TokenHub、不写正式 data/medbox.db。
"""
from __future__ import annotations

import sqlite3
import struct

import pytest

import db
import tokenhub

CHAT_ITEM_KEYS = {"id", "user_id", "role", "content", "created_at", "source"}


def wav_bytes(seconds: float = 0.1, sample_rate: int = 16000) -> bytes:
    """板子会发的 WAV：16kHz / 16-bit / 单声道静音（够 mock ASR 用）。"""
    frames = max(1, int(sample_rate * seconds))
    data = b"\x00\x00" * frames
    header = b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVE"
    header += b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, sample_rate, sample_rate * 2, 2, 16)
    header += b"data" + struct.pack("<I", len(data))
    return header + data


def post_voice(client, *, user_id: str | None = None):
    kwargs: dict = {"files": {"file": ("ask.wav", wav_bytes(), "audio/wav")}}
    if user_id is not None:
        kwargs["data"] = {"user_id": user_id}
    return client.post("/api/device/voice_ask", **kwargs)


# ---------------------------------------------------------------------------
# 1. DB 迁移 / 存储层
# ---------------------------------------------------------------------------
def test_new_database_chat_messages_has_source_column_and_roundtrips(tmp_path):
    path = tmp_path / "new" / "medbox.db"
    db.init_db(path, seed_demo=False, mock_device=True)

    with db.connection(path) as conn:
        columns = {row["name"]: row for row in conn.execute("PRAGMA table_info(chat_messages)").fetchall()}
    assert "source" in columns
    assert columns["source"]["notnull"] == 1 and columns["source"]["dflt_value"] == "'text'"

    text_msg = db.add_chat_message(path, user_id=1, role="user", content="文字问题")
    assert set(text_msg) == CHAT_ITEM_KEYS
    assert text_msg["source"] == "text" and text_msg["created_at"]

    voice_msg = db.add_chat_message(path, user_id=1, role="assistant", content="语音回答", source="voice")
    assert voice_msg["source"] == "voice"

    messages = db.list_chat_messages(path, user_id=1)
    assert [m["source"] for m in messages] == ["text", "voice"]
    assert [m["content"] for m in messages] == ["文字问题", "语音回答"]
    assert all(set(m) == CHAT_ITEM_KEYS for m in messages)
    # limit 仍然是“最新 N 条”，返回也没丢 source
    assert [m["source"] for m in db.list_chat_messages(path, user_id=1, limit=1)] == ["voice"]

    with pytest.raises(ValueError):
        db.add_chat_message(path, user_id=1, role="user", content="x", source="other")
    with pytest.raises(ValueError):
        db.add_chat_message(path, user_id=1, role="system", content="x")


def test_old_chat_table_without_source_is_migrated_and_legacy_rows_are_text(tmp_path):
    old_db = tmp_path / "old" / "medbox.db"
    old_db.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(old_db)
    try:
        conn.executescript(
            "CREATE TABLE chat_messages ("
            "  id INTEGER PRIMARY KEY AUTOINCREMENT,"
            "  user_id INTEGER NOT NULL DEFAULT 1,"
            "  role TEXT NOT NULL CHECK (role IN ('user', 'assistant')),"
            "  content TEXT NOT NULL,"
            "  created_at TEXT NOT NULL"
            ");"
            "INSERT INTO chat_messages (user_id, role, content, created_at) "
            "VALUES (1, 'user', '旧问题', '2026-12-23T08:00:00+08:00');"
            "INSERT INTO chat_messages (user_id, role, content, created_at) "
            "VALUES (1, 'assistant', '旧回答', '2026-12-23T08:00:01+08:00');"
        )
        conn.commit()
    finally:
        conn.close()

    # 迁移前读也不崩：没有 source 列的旧行按下 text 返回
    before = db.list_chat_messages(old_db, user_id=1)
    assert [m["source"] for m in before] == ["text", "text"]

    db.init_db(old_db, seed_demo=False, mock_device=True)

    with db.connection(old_db) as check:
        columns = {row["name"]: row for row in check.execute("PRAGMA table_info(chat_messages)").fetchall()}
    assert "source" in columns
    assert columns["source"]["notnull"] == 1 and columns["source"]["dflt_value"] == "'text'"

    migrated = db.list_chat_messages(old_db, user_id=1)
    assert [m["source"] for m in migrated] == ["text", "text"]
    assert [m["content"] for m in migrated] == ["旧问题", "旧回答"]
    assert [m["created_at"] for m in migrated] == ["2026-12-23T08:00:00+08:00", "2026-12-23T08:00:01+08:00"]
    assert all(set(m) == CHAT_ITEM_KEYS for m in migrated)

    # 迁移后可写 voice；再次 init_db 幂等，不重置来源、不重复写入
    added = db.add_chat_message(old_db, user_id=1, role="user", content="语音问题", source="voice")
    assert added["source"] == "voice"
    db.init_db(old_db, seed_demo=False, mock_device=True)
    after = db.list_chat_messages(old_db, user_id=1)
    assert [m["source"] for m in after] == ["text", "text", "voice"]
    assert [m["id"] for m in after] == [1, 2, 3]


# ---------------------------------------------------------------------------
# 2. /api/chat 文字来源
# ---------------------------------------------------------------------------
def test_chat_post_stores_text_source_and_response_contract_is_compatible(client):
    r = client.post("/api/chat", json={"message": "这个药怎么吃？"})
    assert r.status_code == 200, r.text
    data = r.json()
    # 原响应字段完全保留（不多不少）
    assert set(data) == {"ok", "reply", "user_message_id", "assistant_message_id"}
    assert data["ok"] is True and isinstance(data["reply"], str) and data["reply"]

    items = client.get("/api/chat/messages?user_id=1").json()["items"]
    assert [m["role"] for m in items] == ["user", "assistant"]
    assert [m["source"] for m in items] == ["text", "text"]
    assert [m["user_id"] for m in items] == [1, 1]
    assert [m["id"] for m in items] == [data["user_message_id"], data["assistant_message_id"]]
    assert items[0]["content"] == "这个药怎么吃？" and items[1]["content"] == data["reply"]
    assert all(set(m) == CHAT_ITEM_KEYS for m in items)


def test_chat_post_still_supports_multiple_users_with_text_source(client):
    r = client.post("/api/users", json={"name": "妈妈", "relation": "母亲"})
    assert r.status_code == 201, r.text
    mom = r.json()["item"]
    r = client.post("/api/chat", json={"message": "妈妈的问题", "user_id": mom["id"]})
    assert r.status_code == 200, r.text
    own = client.get(f"/api/chat/messages?user_id={mom['id']}").json()["items"]
    assert [m["source"] for m in own] == ["text", "text"]
    assert [m["user_id"] for m in own] == [mom["id"], mom["id"]]
    assert client.get("/api/chat/messages?user_id=1").json()["items"] == []


# ---------------------------------------------------------------------------
# 3. /api/device/voice_ask 板载语音来源 + user_id
# ---------------------------------------------------------------------------
def test_voice_ask_writes_voice_source_for_user_1_and_get_messages_exposes_it(client):
    r = post_voice(client)
    assert r.status_code == 200, r.text
    body = r.json()
    # 旧字段全在，新增 user_id
    for key in ("ok", "text", "reply", "audio_url", "sample_rate", "channels", "sample_format"):
        assert key in body
    assert body["user_id"] == 1
    assert body["text"] == tokenhub.MOCK_ASR_TEXT and body["reply"] == tokenhub.MOCK_CHAT_REPLY

    items = client.get("/api/chat/messages?user_id=1").json()["items"]
    assert [m["role"] for m in items] == ["user", "assistant"]
    assert [m["source"] for m in items] == ["voice", "voice"]
    assert [m["user_id"] for m in items] == [1, 1]
    assert items[0]["content"] == body["text"] and items[1]["content"] == body["reply"]
    assert all(set(m) == CHAT_ITEM_KEYS for m in items)

    # 之后手机发文字：新增两条仍是 text，列表从前两条 voice 变为后两条 text
    chat = client.post("/api/chat", json={"message": "手机文字输入"})
    assert chat.status_code == 200, chat.text
    items = client.get("/api/chat/messages?user_id=1").json()["items"]
    assert [m["source"] for m in items] == ["voice", "voice", "text", "text"]
    assert items[2]["content"] == "手机文字输入"


def test_voice_ask_accepts_explicit_user_id_1(client):
    r = post_voice(client, user_id="1")
    assert r.status_code == 200, r.text
    assert r.json()["ok"] is True and r.json()["user_id"] == 1
    items = client.get("/api/chat/messages?user_id=1").json()["items"]
    assert [m["source"] for m in items] == ["voice", "voice"]
    assert [m["role"] for m in items] == ["user", "assistant"]
    assert [m["user_id"] for m in items] == [1, 1]


@pytest.mark.parametrize("bad_uid", ["2", "0", "-1", "abc", "1.5"])
def test_voice_ask_rejects_invalid_user_id_without_side_effects(client, monkeypatch, bad_uid):
    called: list[str] = []

    def fake_asr(*args, **kwargs):
        called.append("asr")
        return {"ok": True, "text": "不该走到这里"}

    monkeypatch.setattr(client.app.state.tokenhub, "asr", fake_asr)
    r = post_voice(client, user_id=bad_uid)
    assert r.status_code == 400, (bad_uid, r.text)
    body = r.json()
    assert body["ok"] is False
    assert "当前仅支持单用户 user_id=1" in body["error"]
    assert called == []
    assert client.get("/api/chat/messages").json()["items"] == []
    audio_dir = client.gateway_config.audio_dir
    assert not audio_dir.exists() or not any(audio_dir.iterdir())
