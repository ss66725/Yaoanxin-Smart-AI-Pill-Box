"""环境越界时的语音播报：文案构造 + 网关入队 remind(音频) 命令。"""

from __future__ import annotations

import time

import app as gateway_app


def test_build_environment_voice_text_high_low_and_normal():
    kw = dict(temp_min_c=2.0, temp_max_c=30.0, humidity_min_pct=20.0, humidity_max_pct=70.0)
    high = gateway_app.build_environment_voice_text(35.0, 50.0, **kw)
    assert "温度偏高" in high and "35摄氏度" in high and "超过上限30摄氏度" in high
    assert "请检查药盒环境" in high
    low = gateway_app.build_environment_voice_text(1.0, 50.0, **kw)
    assert "温度偏低" in low and "低于下限2摄氏度" in low
    humid = gateway_app.build_environment_voice_text(25.0, 80.0, **kw)
    assert "湿度偏高" in humid and "80%" in humid and "超过上限70%" in humid
    assert gateway_app.build_environment_voice_text(25.0, 50.0, **kw) == ""
    both = gateway_app.build_environment_voice_text(35.0, 80.0, **kw)
    assert "温度偏高" in both and "湿度偏高" in both


def test_environment_alert_enqueues_voice_announcement_once(make_config, run_gateway):
    cfg = make_config(env_voice_alert_enabled=True, mock_device=False, tokenhub_mock=True)
    with run_gateway(cfg) as c:
        first = c.post("/api/device/environment", json={"temp_c": 35.0, "humidity_pct": 50.0})
        assert first.status_code == 200
        body = first.json()
        assert body["newly_alert"] is True and body["alert"] is True
        assert "温度偏高" in " ".join(body["reasons"])

        # 后台线程先等板子蜂鸣结束，再 TTS（mock 立即返回）并入队 remind 音频命令。
        command = None
        deadline = time.monotonic() + 6.0
        while time.monotonic() < deadline:
            got = c.get("/api/device/command?device_id=medbox-01").json()
            if got.get("cmd") == "remind":
                command = got
                break
            time.sleep(0.15)
        assert command is not None, "环境告警后没有下发语音播报命令"
        assert command["audio_url"].startswith("/api/audio/tts_cache_")
        assert command["reminder_id"] is None
        audio = c.get(command["audio_url"])
        assert audio.status_code == 200 and audio.content.startswith(b"\x00\x00")

        # 持续越界（未恢复）不再重复入队/重复播报
        again = c.post("/api/device/environment", json={"temp_c": 36.0, "humidity_pct": 50.0}).json()
        assert again["alert"] is True and again["newly_alert"] is False
        time.sleep(1.6)
        assert c.get("/api/device/command?device_id=medbox-01").json() == {"cmd": "none", "id": None}
