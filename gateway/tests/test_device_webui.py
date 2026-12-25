"""首页“三仓药盒 / 温湿度”卡片的静态断言（不启动浏览器、不连网关、不导入 app）。

只读 web/index.html、web/app.js、web/style.css，检查：
- 卡片结构与位置（ESP32 预览之后、今日记录之前）；
- 前端契约：POST /api/device/servo {slot, action}、状态只来自 dashboard；
- 旧网关缺字段时的降级文案；XSS 转义与 aria-label；
- 窄屏（320px）不横向溢出的 CSS 约束。
"""
from __future__ import annotations

from pathlib import Path

WEB_DIR = Path(__file__).resolve().parents[1] / "web"


def _read(name: str) -> str:
    return (WEB_DIR / name).read_text(encoding="utf-8")


def test_index_has_servo_and_env_cards_in_right_place():
    html = _read("index.html")

    for marker in (
        'id="servoCard"',
        'id="servoList"',
        'id="servoBadge"',
        "三仓药盒",
        'id="envCard"',
        'id="envBody"',
        'id="envBadge"',
        "温湿度",
    ):
        assert marker in html, marker

    # 位置：ESP32 预览之后、今日记录之前
    camera = html.index('id="cameraCard"')
    servo = html.index('id="servoCard"')
    env = html.index('id="envCard"')
    today = html.index("<h2>今日记录</h2>")
    assert camera < servo < env < today


def test_app_js_servo_contract_and_dashboard_only_state():
    js = _read("app.js")

    # 命令契约：POST /device/servo + slot + action
    assert "'/device/servo'" in js
    assert "slot: Number(slot), action: which" in js
    assert "state.servoBusy[key] = which" in js          # 提交中 disable
    assert "'发送中…'" in js
    assert "命令已发送，等待药盒执行" in js

    # 状态只来自 dashboard：命令成功后轮询 dashboard，而不是本地改 state
    assert "function pollServoState" in js
    assert "await uget('/dashboard')" in js
    assert "if (row && row.state === action) return;" in js
    assert "servo_states" in js

    # 旧网关降级：缺字段 → 暂不支持；字段为 null/空 → 尚未上报
    assert "function dashHas" in js
    assert "网关暂不支持三仓状态" in js
    assert "网关暂不支持环境数据" in js
    assert "尚未上报" in js
    assert "暂无告警" in js

    # 告警文案与阈值
    assert "环境超出设定范围，请检查药盒存放环境（非医疗诊断）" in js
    assert "environment_alerts" in js
    assert "temp_min_c" in js and "humidity_max_pct" in js

    # 渲染挂到 renderHome（refreshAll / 定时刷新 / 开盖都会走它），避免旧内容残留
    assert "function renderDevicePanels" in js
    home = js.index("function renderHome()")
    assert "renderDevicePanels();" in js[home:home + 900]


def test_app_js_escapes_and_labels():
    js = _read("app.js")

    # 沿用现有 esc() 转义，不拼接原始字段
    assert "function esc(" in js
    for snippet in (
        "esc(meta.label)",
        "esc(info.text)",
        "esc(metaText)",
        "esc(message)",
        "esc(envValue(env.temp_c, '°C'))",
        "esc(thParts.join(' · '))",
    ):
        assert snippet in js, snippet

    # 按钮带 aria-label（含仓位名）
    assert 'aria-label="打开${esc(meta.label)}仓门"' in js
    assert 'aria-label="关闭${esc(meta.label)}仓门"' in js


def test_style_css_has_narrow_screen_safe_layout():
    css = _read("style.css")

    for marker in (
        ".servo-card",
        ".servo-slot",
        ".servo-state.open",
        ".servo-state.closed",
        ".servo-state.unknown",
        ".servo-actions",
        "grid-template-columns: repeat(2, minmax(0, 1fr))",
        ".env-metric.alert",
        ".env-status.alert",
        ".env-alert-row.recovered",
        ".env-alerts-empty",
    ):
        assert marker in css, marker

    # 窄屏兜底：卡片与子元素允许收缩，不产生横向溢出
    assert "min-width: 0" in css
    assert "@media (max-width: 390px)" in css
    narrow = css[css.index("@media (max-width: 390px)"):]
    assert ".servo-actions .btn" in narrow
    assert ".env-metric strong" in narrow
