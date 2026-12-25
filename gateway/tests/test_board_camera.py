"""ESP32 板载摄像头相关测试（离线）：RGB565 big-endian → PNG、snapshot、medicine_scan。

- 全部使用合成帧；httpx.get 一律 monkeypatch（或 conftest 的 BOARD_URL=http://127.0.0.1:9），
  不访问真实板子 10.164.233.157；
- TokenHub 走 mock（tokenhub_mock=True）或替换 client.vision，不访问外网、不使用真实 Key。
"""
from __future__ import annotations

import json
import struct
import zlib

import httpx
import pytest

import app as gateway_app

BOARD_URL = "http://board.test:8080"  # 仅测试用假地址；httpx.get 被 mock，不会真的解析/连接
FRAME_URL = BOARD_URL + "/frame.rgb565"
W = H = 240
RAW_BYTES = W * H * 2  # 115200
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


# ---------------------------------------------------------------------------
# 合成帧 + 极简 PNG 解码（不依赖 Pillow/numpy）
# ---------------------------------------------------------------------------
def expand_rgb565(value: int) -> tuple[int, int, int]:
    """独立参考实现：按 255/31、255/63 四舍五入缩放（与“高位复制”最多差 1）。"""
    r5 = (value >> 11) & 0x1F
    g6 = (value >> 5) & 0x3F
    b5 = value & 0x1F
    return ((r5 * 255 + 15) // 31, (g6 * 255 + 31) // 63, (b5 * 255 + 15) // 31)


def expand_rgb565_replicated(value: int) -> tuple[int, int, int]:
    """文档约定的“高位复制”扩展：R/B 用 v<<3|v>>2，G 用 v<<2|v>>4。"""
    r5 = (value >> 11) & 0x1F
    g6 = (value >> 5) & 0x3F
    b5 = value & 0x1F
    return ((r5 << 3) | (r5 >> 2), (g6 << 2) | (g6 >> 4), (b5 << 3) | (b5 >> 2))


def frame_values() -> list[int]:
    """240×240 合成像素值：整帧渐变 + 四角已知纯色（红/绿/蓝/白）。"""
    values = [((x * 7 + y * 13) & 0xFFFF) for y in range(H) for x in range(W)]
    corners = {
        (0, 0): 0xF800,          # 红
        (W - 1, 0): 0x07E0,      # 绿
        (0, H - 1): 0x001F,      # 蓝
        (W - 1, H - 1): 0xFFFF,  # 白
    }
    for (x, y), value in corners.items():
        values[y * W + x] = value
    return values


def pack_be(values: list[int]) -> bytes:
    """按 big-endian 打包 RGB565（每像素高字节在前）。"""
    return b"".join(struct.pack(">H", value) for value in values)


def make_frame() -> bytes:
    return pack_be(frame_values())


def decode_png(png: bytes):
    """校验并解码本模块会产出的 PNG（8-bit RGB、filter 0、无隔行）。

    返回 (width, height, rows, chunk_types)，其中 rows[y] 是 bytes（长度 width*3）。
    """
    assert isinstance(png, (bytes, bytearray)) and bytes(png[:8]) == PNG_SIGNATURE
    pos = 8
    chunks: list[tuple[bytes, bytes]] = []
    idat = bytearray()
    while pos < len(png):
        (length,) = struct.unpack(">I", png[pos:pos + 4])
        ctype = bytes(png[pos + 4:pos + 8])
        data = bytes(png[pos + 8:pos + 8 + length])
        (crc,) = struct.unpack(">I", png[pos + 8 + length:pos + 12 + length])
        assert crc == (zlib.crc32(ctype + data) & 0xFFFFFFFF), f"CRC 不正确：{ctype!r}"
        chunks.append((ctype, data))
        if ctype == b"IDAT":
            idat += data
        pos += 12 + length
    assert pos == len(png) and chunks, "PNG 块长度不自洽"
    types = [ctype for ctype, _ in chunks]
    assert types[0] == b"IHDR" and types[-1] == b"IEND" and chunks[-1][1] == b""
    width, height, depth, color, comp, filt, interlace = struct.unpack(">IIBBBBB", chunks[0][1])
    assert (depth, color, comp, filt, interlace) == (8, 2, 0, 0, 0)
    raw = zlib.decompress(bytes(idat))
    stride = width * 3 + 1
    assert len(raw) == height * stride
    rows = []
    for y in range(height):
        line = raw[y * stride:(y + 1) * stride]
        assert line[0] == 0, "扫描行 filter 应为 0"
        rows.append(line[1:])
    return width, height, rows, types


def pixel_at(rows: list[bytes], x: int, y: int) -> tuple[int, int, int]:
    r, g, b = rows[y][x * 3:x * 3 + 3]
    return r, g, b


# ---------------------------------------------------------------------------
# 假板子：monkeypatch gateway_app.httpx.get（只替换测试进程的 HTTP 调用）
# ---------------------------------------------------------------------------
def install_board(monkeypatch, *, payload: bytes | None = None, status: int = 200, error: Exception | None = None):
    calls: list[tuple[str, dict]] = []

    def fake_get(url, **kwargs):
        calls.append((str(url), kwargs))
        if error is not None:
            raise error
        return httpx.Response(status, content=payload or b"", request=httpx.Request("GET", url))

    monkeypatch.setattr(gateway_app.httpx, "get", fake_get)
    return calls


# ---------------------------------------------------------------------------
# 1. RGB565 big-endian → PNG 纯函数
# ---------------------------------------------------------------------------
def test_rgb565be_to_png_known_colors_and_big_endian_order():
    values = [0xF800, 0x07E0, 0x001F, 0xFFFF, 0x0000, 0x8410, 0x1234, 0xABCD]
    raw = pack_be(values)
    # 纯红 0xF800 在原始帧里必须是 F8 00（高字节在前）；若按小端读会变成别的颜色
    assert raw[:2] == b"\xf8\x00"

    png = gateway_app.rgb565be_to_png(raw, width=4, height=2)
    width, height, rows, types = decode_png(png)
    assert (width, height) == (4, 2)
    assert types == [b"IHDR", b"IDAT", b"IEND"]
    assert pixel_at(rows, 0, 0) == (255, 0, 0)
    assert pixel_at(rows, 1, 0) == (0, 255, 0)
    assert pixel_at(rows, 2, 0) == (0, 0, 255)
    assert pixel_at(rows, 3, 0) == (255, 255, 255)
    assert pixel_at(rows, 0, 1) == (0, 0, 0)
    assert pixel_at(rows, 1, 1) == (132, 130, 132)  # 0x8410 中灰
    for index, value in enumerate(values):
        got = pixel_at(rows, index % 4, index // 4)
        assert got == expand_rgb565_replicated(value)
        # 两种常见 8-bit 扩展（高位复制 vs 四舍五入缩放）最多差 1，确保没有通道/字节序错误
        assert all(abs(a - b) <= 1 for a, b in zip(got, expand_rgb565(value)))


def test_rgb565be_to_png_full_240x240_frame():
    values = frame_values()
    raw = pack_be(values)
    assert len(raw) == RAW_BYTES

    png = gateway_app.rgb565be_to_png(raw)  # 默认尺寸就是 240×240
    assert png[:8] == PNG_SIGNATURE
    assert png == gateway_app.rgb565be_to_png(raw)  # 输出确定（zlib 参数固定）

    width, height, rows, types = decode_png(png)
    assert (width, height) == (240, 240)
    assert types[0] == b"IHDR" and types[-1] == b"IEND"
    assert pixel_at(rows, 0, 0) == (255, 0, 0)
    assert pixel_at(rows, 239, 0) == (0, 255, 0)
    assert pixel_at(rows, 0, 239) == (0, 0, 255)
    assert pixel_at(rows, 239, 239) == (255, 255, 255)
    # 整帧 57600 个像素逐一与独立参考实现比对（同时验证每行 stride 与 filter 字节）
    for index, value in enumerate(values):
        y, x = divmod(index, W)
        got = pixel_at(rows, x, y)
        assert got == expand_rgb565_replicated(value), (x, y, hex(value))
        assert all(abs(a - b) <= 1 for a, b in zip(got, expand_rgb565(value)))


def test_rgb565be_to_png_horizontal_flip_only_reverses_columns():
    # 1x2 帧：左红右蓝；翻正后左蓝右红，行数不变
    raw = pack_be([0xF800, 0x001F])
    normal = gateway_app.rgb565be_to_png(raw, width=2, height=1)
    flipped = gateway_app.rgb565be_to_png(raw, width=2, height=1, flip_horizontal=True)
    _, _, normal_rows, _ = decode_png(normal)
    _, _, flipped_rows, _ = decode_png(flipped)
    assert pixel_at(normal_rows, 0, 0) == (255, 0, 0)
    assert pixel_at(normal_rows, 1, 0) == (0, 0, 255)
    assert pixel_at(flipped_rows, 0, 0) == (0, 0, 255)
    assert pixel_at(flipped_rows, 1, 0) == (255, 0, 0)


def test_rgb565be_to_png_rotation_directions_and_shape():
    # 2x2 帧：左上红、右上绿、左下蓝、右下白（大端）
    values = [0xF800, 0x07E0, 0x001F, 0xFFFF]
    raw = pack_be(values)

    # 不旋转：宽高不变
    _, _, rows0, _ = decode_png(gateway_app.rgb565be_to_png(raw, width=2, height=2))
    assert pixel_at(rows0, 0, 0) == (255, 0, 0)
    assert pixel_at(rows0, 1, 0) == (0, 255, 0)
    assert pixel_at(rows0, 0, 1) == (0, 0, 255)
    assert pixel_at(rows0, 1, 1) == (255, 255, 255)

    # 顺时针 90：原来的左下角转到左上
    png90 = gateway_app.rgb565be_to_png(raw, width=2, height=2, rotate=90)
    w90, h90, rows90, _ = decode_png(png90)
    assert (w90, h90) == (2, 2)
    assert pixel_at(rows90, 0, 0) == (0, 0, 255)   # 原左下
    assert pixel_at(rows90, 1, 0) == (255, 0, 0)   # 原左上
    assert pixel_at(rows90, 0, 1) == (255, 255, 255)  # 原右下
    assert pixel_at(rows90, 1, 1) == (0, 255, 0)   # 原右上

    # 非正方形：90/270 输出宽高互换
    raw23 = pack_be([0xF800] * 6)  # width=3,height=2
    w2, h2, _, _ = decode_png(gateway_app.rgb565be_to_png(raw23, width=3, height=2, rotate=90))
    assert (w2, h2) == (2, 3)
    w3, h3, _, _ = decode_png(gateway_app.rgb565be_to_png(raw23, width=3, height=2, rotate=270))
    assert (w3, h3) == (2, 3)

    # 非法角度报错
    with pytest.raises(ValueError):
        gateway_app.rgb565be_to_png(raw, width=2, height=2, rotate=45)


def test_normalize_board_rotate_defaults_and_validation():
    assert gateway_app.normalize_board_rotate(None) == 90
    assert gateway_app.normalize_board_rotate("") == 90
    assert gateway_app.normalize_board_rotate("0") == 0
    assert gateway_app.normalize_board_rotate("180") == 180
    assert gateway_app.normalize_board_rotate("270") == 270
    assert gateway_app.normalize_board_rotate("45") == 90   # 非法回落默认
    assert gateway_app.normalize_board_rotate("abc") == 90


@pytest.mark.parametrize(
    "bad",
    [
        b"",
        b"\x00",
        b"\x00" * (RAW_BYTES - 1),
        b"\x00" * (RAW_BYTES + 1),
        b"\x00" * (RAW_BYTES + 100),
        b"\xff" * 57600,  # 少一半：把 RGB565 当成 RGB888 的错误长度
        b"not a frame",
    ],
)
def test_rgb565be_to_png_rejects_wrong_length(bad):
    with pytest.raises(ValueError, match="长度"):
        gateway_app.rgb565be_to_png(bad)


def test_rgb565be_to_png_rejects_bad_dimensions_and_type():
    with pytest.raises(ValueError):
        gateway_app.rgb565be_to_png(b"", width=0, height=240)
    with pytest.raises(ValueError):
        gateway_app.rgb565be_to_png("not-bytes")  # 非字节串 → ValueError（由接口层转 502）
    with pytest.raises(ValueError):
        gateway_app.rgb565be_to_png(make_frame(), width=120, height=120)


# ---------------------------------------------------------------------------
# 2. Config.board_url
# ---------------------------------------------------------------------------
def _cfg_from_env(tmp_path, **overrides):
    return gateway_app.Config.from_env(
        base_dir=tmp_path,
        db_path=tmp_path / "data" / "cfg.db",
        web_dir=tmp_path / "web",
        seed_demo=False,
        scheduler_enabled=False,
        mock_device=True,
        tokenhub_mock=True,
        **overrides,
    )


def test_board_url_config_default_env_and_override(monkeypatch, tmp_path):
    monkeypatch.delenv("BOARD_URL", raising=False)
    cfg = _cfg_from_env(tmp_path)
    assert gateway_app.DEFAULT_BOARD_URL == "http://10.164.233.157:8080"
    assert cfg.board_url == gateway_app.DEFAULT_BOARD_URL
    assert gateway_app.board_frame_url(cfg.board_url) == "http://10.164.233.157:8080/frame.rgb565"

    monkeypatch.setenv("BOARD_URL", "  http://192.0.2.10:8081/  ")
    assert _cfg_from_env(tmp_path).board_url == "http://192.0.2.10:8081"

    monkeypatch.setenv("BOARD_URL", "   ")
    assert _cfg_from_env(tmp_path).board_url == gateway_app.DEFAULT_BOARD_URL

    # 显式覆盖优先于环境变量；尾斜杠会被规整掉
    cfg = _cfg_from_env(tmp_path, board_url="http://127.0.0.1:12345/")
    assert cfg.board_url == "http://127.0.0.1:12345"
    assert gateway_app.board_frame_url(cfg.board_url) == "http://127.0.0.1:12345/frame.rgb565"


def test_default_test_config_never_points_at_real_board(make_config):
    cfg = make_config()
    assert cfg.board_url == "http://127.0.0.1:9"  # conftest 的隔离默认值，避免单测误连真实板子


# ---------------------------------------------------------------------------
# 3. GET /api/camera/snapshot.png
# ---------------------------------------------------------------------------
def test_snapshot_returns_png_with_no_store_from_configured_board(make_config, run_gateway, monkeypatch, tmp_path):
    raw = make_frame()
    calls = install_board(monkeypatch, payload=raw)
    cfg = make_config(board_url=BOARD_URL + "/", db_path=tmp_path / "snap" / "snap.db")
    with run_gateway(cfg) as c:
        r = c.get("/api/camera/snapshot.png")

    assert r.status_code == 200
    assert r.headers["content-type"] == "image/png"
    assert r.headers["cache-control"] == "no-store"
    assert r.content[:8] == PNG_SIGNATURE
    assert r.content == gateway_app.rgb565be_to_png(raw, flip_horizontal=True, rotate=90)
    width, height, rows, _ = decode_png(r.content)
    assert (width, height) == (240, 240)
    # 已 flip + 顺时针 90°：四角重新映射
    assert pixel_at(rows, 0, 0) == (255, 255, 255)
    assert pixel_at(rows, 239, 0) == (0, 255, 0)
    assert pixel_at(rows, 0, 239) == (0, 0, 255)
    assert pixel_at(rows, 239, 239) == (255, 0, 0)

    # 用 Config.board_url 拼地址（尾斜杠已规整）；超时 8 秒；局域网直连不走系统代理
    assert len(calls) == 1
    url, kwargs = calls[0]
    assert url == FRAME_URL
    assert kwargs["timeout"] == 8.0
    assert kwargs["follow_redirects"] is False
    assert kwargs["trust_env"] is False


def test_snapshot_uses_configured_board_url_not_a_hardcoded_one(make_config, run_gateway, monkeypatch, tmp_path):
    calls = install_board(monkeypatch, payload=make_frame())
    cfg = make_config(board_url="http://127.0.0.1:18080", db_path=tmp_path / "snap2" / "snap.db")
    with run_gateway(cfg) as c:
        r = c.get("/api/camera/snapshot.png")
    assert r.status_code == 200
    # 请求发往 Config.board_url（测试里覆盖成回环地址），不写死真实板子 IP
    assert gateway_app.board_frame_url(cfg.board_url) == "http://127.0.0.1:18080/frame.rgb565"
    assert [url for url, _ in calls] == ["http://127.0.0.1:18080/frame.rgb565"]


@pytest.mark.parametrize(
    "payload, status, error, expect",
    [
        (b"", 200, None, "115200"),
        (b"\x00" * (RAW_BYTES - 1), 200, None, "115200"),
        (b"\x00" * (RAW_BYTES + 2), 200, None, "115200"),
        (b"not a frame", 200, None, "115200"),
        (b"oops", 500, None, "HTTP 500"),
        (b"", 404, None, "HTTP 404"),
        (None, 302, None, "HTTP 302"),  # 不跟随重定向，直接按失败处理
        (None, 200, httpx.ConnectError("connection refused"), "未响应"),
        (None, 200, httpx.ConnectTimeout("connect timed out"), "未响应"),
        (None, 200, httpx.ReadTimeout("read timed out"), "未响应"),
        (None, 200, httpx.InvalidURL("bad url"), "未响应"),
    ],
)
def test_snapshot_board_failures_return_502_json(client, monkeypatch, payload, status, error, expect):
    calls = install_board(monkeypatch, payload=payload, status=status, error=error)
    r = client.get("/api/camera/snapshot.png")

    assert r.status_code == 502
    assert r.headers["content-type"].startswith("application/json")
    body = r.json()
    assert set(body) == {"ok", "error"}
    assert body["ok"] is False and expect in body["error"]
    assert "PNG" not in r.text  # 不是图片，也没有未处理异常堆栈
    assert len(calls) == 1
    # 失败路径同样只用测试配置里的地址，不指向真实板子
    assert calls[0][0] == "http://127.0.0.1:9/frame.rgb565"
    assert calls[0][1]["timeout"] == 8.0


# ---------------------------------------------------------------------------
# 4. POST /api/device/medicine_scan
# ---------------------------------------------------------------------------
def test_medicine_scan_with_mock_tokenhub_success_and_no_side_effects(make_config, run_gateway, monkeypatch, tmp_path):
    calls = install_board(monkeypatch, payload=make_frame())
    cfg = make_config(board_url=BOARD_URL)
    with run_gateway(cfg) as c:
        r = c.post("/api/device/medicine_scan")
        assert r.status_code == 200, r.text
        data = r.json()
        assert set(data) == {"ok", "medicine", "raw", "need_confirm", "source"}
        assert data["ok"] is True
        assert data["need_confirm"] is True
        assert data["source"] == "esp32-board"
        assert data["medicine"] == {"name": "阿司匹林肠溶片", "spec": "100mg", "usage": "每日一次，每次1片"}
        assert json.loads(data["raw"]) == data["medicine"]

        # 只给建议：不自动写药品库、不产生用药事件/提醒
        assert c.get("/api/medicines").json()["items"] == []
        assert c.get("/api/events").json()["items"] == []
        dash = c.get("/api/dashboard").json()
        assert dash["today_events"] == [] and dash["due_reminders"] == []
        assert dash["medicines_count"] == 0
        # 不保存原图（SAVE_UPLOADS=0）
        assert not cfg.uploads_dir.exists()

    assert len(calls) == 1 and calls[0][0] == FRAME_URL and calls[0][1]["timeout"] == 8.0


def test_medicine_scan_sends_generated_png_to_vision_and_returns_contract(make_config, run_gateway, monkeypatch):
    raw = make_frame()
    expected_png = gateway_app.rgb565be_to_png(raw, flip_horizontal=True, rotate=90)
    install_board(monkeypatch, payload=raw)
    cfg = make_config(board_url=BOARD_URL)
    seen: list[tuple[bytes, str]] = []
    raw_text = '{"name":"布洛芬缓释胶囊","spec":"0.3g","usage":"每日2次，每次1粒"}'
    medicine = {"name": "布洛芬缓释胶囊", "spec": "0.3g", "usage": "每日2次，每次1粒"}

    with run_gateway(cfg) as c:
        def fake_vision(image_bytes, mime):
            seen.append((image_bytes, mime))
            return {"ok": True, "medicine": dict(medicine), "raw": raw_text}

        c.app.state.tokenhub.vision = fake_vision
        r = c.post("/api/device/medicine_scan")
        assert r.status_code == 200, r.text
        assert r.json() == {
            "ok": True,
            "medicine": medicine,
            "raw": raw_text,
            "need_confirm": True,
            "source": "esp32-board",
        }
        assert c.get("/api/medicines").json()["items"] == []
        assert c.get("/api/events").json()["items"] == []
        assert not cfg.uploads_dir.exists()

    # 传给 client.vision 的就是板子当前帧转出的 PNG（不是原图、不是 JPEG）
    assert seen == [(expected_png, "image/png")]
    assert seen[0][0][:8] == PNG_SIGNATURE


@pytest.mark.parametrize(
    "model_result, expect_error, expect_raw",
    [
        (
            {
                "ok": False,
                "error": "无法从模型输出中解析出识药 JSON（请重试或手动填写）",
                "raw": "抱歉，这张图片太模糊了。",
            },
            "解析",
            "抱歉，这张图片太模糊了。",
        ),
        (
            {"ok": False, "error": "TokenHub 请求超时（120 秒）", "raw": ""},
            "超时",
            "",
        ),
        ({"ok": True, "medicine": None}, "未返回可用", ""),
        ({"ok": True, "medicine": "oops", "raw": "不是对象"}, "未返回可用", "不是对象"),
        ({"ok": True, "raw": "缺少 medicine 字段"}, "未返回可用", "缺少 medicine 字段"),
    ],
)
def test_medicine_scan_model_failure_returns_502_with_raw(client, monkeypatch, model_result, expect_error, expect_raw):
    install_board(monkeypatch, payload=make_frame())
    client.app.state.tokenhub.vision = lambda image_bytes, mime: dict(model_result)

    r = client.post("/api/device/medicine_scan")
    assert r.status_code == 502
    body = r.json()
    assert set(body) == {"ok", "error", "raw"}
    assert body["ok"] is False
    assert expect_error in body["error"] and isinstance(body["error"], str)
    assert body["raw"] == expect_raw

    # 失败时不写库、不记录事件、不保存原图
    assert client.get("/api/medicines").json()["items"] == []
    assert client.get("/api/events").json()["items"] == []
    assert not client.gateway_config.uploads_dir.exists()


@pytest.mark.parametrize(
    "payload, status, error, expect",
    [
        (b"\x00" * 10, 200, None, "115200"),
        (b"\x00" * (RAW_BYTES + 1), 200, None, "115200"),
        (b"", 200, None, "115200"),
        (b"oops", 500, None, "HTTP 500"),
        (None, 200, httpx.ConnectError("connection refused"), "未响应"),
        (None, 200, httpx.ReadTimeout("read timed out"), "未响应"),
    ],
)
def test_medicine_scan_board_failure_returns_502_without_calling_vision(
    client, monkeypatch, payload, status, error, expect
):
    install_board(monkeypatch, payload=payload, status=status, error=error)
    vision_calls: list[tuple[bytes, str]] = []

    def fake_vision(image_bytes, mime):
        vision_calls.append((image_bytes, mime))
        return {"ok": True, "medicine": {"name": "不该被调用"}, "raw": ""}

    client.app.state.tokenhub.vision = fake_vision

    r = client.post("/api/device/medicine_scan")
    assert r.status_code == 502
    body = r.json()
    assert set(body) == {"ok", "error", "raw"}
    assert body["ok"] is False and body["raw"] == ""
    assert expect in body["error"]

    assert vision_calls == []  # 没拿到合法帧，不能调模型
    assert client.get("/api/medicines").json()["items"] == []
    assert client.get("/api/events").json()["items"] == []
    assert not client.gateway_config.uploads_dir.exists()


# ---------------------------------------------------------------------------
# 5. 首页静态资源包含实时预览 / 拍药盒卡片（轻量静态检查，不启动浏览器）
# ---------------------------------------------------------------------------
def test_web_page_contains_board_preview_and_scan_controls():
    web_dir = gateway_app.BASE_DIR / "web"
    html = (web_dir / "index.html").read_text(encoding="utf-8")
    js = (web_dir / "app.js").read_text(encoding="utf-8")
    css = (web_dir / "style.css").read_text(encoding="utf-8")

    for marker in (
        'id="cameraCard"',
        'id="cameraPreview"',
        'width="240" height="240"',
        'id="cameraRefreshBtn"',
        "刷新画面",
        'id="cameraScanBtn"',
        "用板子拍药盒",
        'id="cameraStatus"',
        'id="cameraPlaceholder"',
        'id="scanName"',
        'id="scanSpec"',
        'id="scanUsage"',
        "模型建议，必须人工核对；不会自动保存或标记已服用。",
    ):
        assert marker in html, marker

    for marker in (
        "/api/camera/snapshot.png?t=",
        "'/device/medicine_scan'",
        "板子抓图识别中…",
        "visibilitychange",
        "document.visibilityState",
        "state.tab === 'home'",
        "!state.busy.cameraScan",
        "!modal.hidden",
    ):
        assert marker in js, marker

    for marker in (".camera-stage", ".camera-preview", ".camera-placeholder", ".scan-result", ".scan-notice"):
        assert marker in css, marker
