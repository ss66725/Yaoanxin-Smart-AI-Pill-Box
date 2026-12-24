# Yaoanxin · Smart AI Pill Box

**An open-source home-medication safety prototype from a real family caregiving need.**  
**Confirm first, then open.** A reminder and record assistant—not an AI doctor, not an automatic dispenser.

[中文 README](README.md) · [Architecture](docs/ARCHITECTURE.md) · [Project story](docs/PROJECT_STORY.md) · [Hardware](docs/HARDWARE.md) · [API v0.2](docs/API_CONTRACT-v0.2.md) · [Safety](docs/SAFETY_AND_PRIVACY.md)

> **Status:** hackathon / innovation-camp engineering prototype (`v0.2`, 2026-12-24). It is **not a medical device** and has not been clinically validated. The software flow and some board camera / local face / board-capture medicine-recognition paths have been tested; real servo lid-opening, physical screens, BLE + cloud, etc. remain unverified. See [TESTING.md](docs/TESTING.md).

## What it does

1. **Photo → candidate medicine info** (name / spec / general directions), always **verified and corrected by a human**.
2. **Personal medication plan** (times / dose count) is saved only after review.
3. **Scheduled reminders** (gateway scheduler + Web banner + TTS when the gateway is running).
4. **User confirms → open single compartment** (current default is a **mock device**; real single-servo firmware is not yet accepted).
5. **Manual feedback** (`taken` / `missed`) is separate from `opened`; opening a lid does **not** automatically mean “taken”.
6. **v0.2 additions:** family profiles (multi-user), AI text chat, 7/30-day deterministic medication-record summary, soft-delete/restore, camera preview + board-capture medicine scan APIs.

## Three separations

- **Package recognition ≠ personal medication plan.** AI only provides candidates; a human confirms them.
- **Reminder ≠ opening.** Reminders do not auto-open; the user acts explicitly (currently a UI button, not identity verification).
- **Device action ≠ medication taken.** `opened` and `taken` are separate events; no feedback stays pending; no automatic missed-dose inference.

## Architecture (short)

```text
Phone Web / Flutter App
        │ LAN HTTP (no auth; trusted LAN only)
        ▼
PC Gateway — FastAPI + SQLite (port 8000; mock device default; scheduler)
        ├─ TokenHub (language / vision / ASR / TTS; key only in local gateway/.env)
        ├─ ESP32-S3 s3-face (camera 240x240, local face ID, HTTP check-in, board-capture medicine scan)
        └─ ESP32-S3 s3-main (Arduino single-servo / button firmware; separate branch, not yet field-accepted)
```

See [ARCHITECTURE.md](docs/ARCHITECTURE.md) for details and [HARDWARE.md](docs/HARDWARE.md) for pin/power safety.

## Verified at a glance (2026-12-24 local records)

- Gateway `pytest`: **135 passed, 1 warning** (offline mock; `TOKENHUB_MOCK=1`).
- Flutter: `analyze` clean; **48 tests passed**; arm64 release APK built (~18.3 MB), **not yet tapped on a real phone** at that time.
- Web headless QA: **99 assertions** against mock; also checked against a real v0.2 gateway with an isolated test DB.
- `s3-face` board baseline: 240×240 RGB565 camera capture, local face ID1 ~0.60 / gateway record ~0.67 similarity, board-capture vision returned a test medicine name (suggestion only).
- **Not verified:** real servo lid opening, TFT screen (not delivered), 3-servo/PCA9685 wiring, simultaneous WiFi + BLE + camera (failed due to internal RAM → now mutually exclusive, new firmware compiled but not flashed), phone BLE app, cloud deployment. Current gateway default is `mock_device:true`.

## Quick start (offline mock, no AI key)

```powershell
cd gateway
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
Copy-Item .env.example .env      # defaults: TOKENHUB_MOCK=1, MOCK_DEVICE=1, SEED_DEMO=1
.\.venv\Scripts\python.exe -m uvicorn app:app --host 0.0.0.0 --port 8000
```

Open `http://127.0.0.1:8000/` (or `http://<PC-IP>:8000/` from a phone on the same LAN/hotspot).  
Tests: `$env:TOKENHUB_MOCK="1"; .\.venv\Scripts\python.exe -m pytest -q`.

For a real TokenHub run, put **your own key** in local `gateway/.env` only and set `TOKENHUB_MOCK=0`; never commit `.env`. For Flutter/firmware build steps see component READMEs and [HARDWARE.md](docs/HARDWARE.md).

## Safety boundaries

- **No diagnosis, no automatic dispensing/dose adjustment, no medical-grade accuracy claims.**
- Always manually confirm medicine recognition; ask a doctor/pharmacist when uncertain.
- **Lid opened ≠ taken.** No automatic “missed” inference; records are manual events.
- Face is only an identity reminder/check-in, **not** an access-control or open-lid gate; no liveness detection.
- Multi-user is a family profile feature with **no PIN/auth**; LAN only; do not expose ports to the internet.
- API keys belong only in local `gateway/.env`; no real patient/family data, face DB, or real medicine photos are included.
- Not medical advice or a medical device; see [SAFETY_AND_PRIVACY.md](docs/SAFETY_AND_PRIVACY.md).

## Repository layout

`gateway/` (FastAPI + Web + tests), `app/` (Flutter), `firmware/s3-main/` (Arduino single-servo skeleton), `firmware/s3-face/` (ESP-IDF/ESP-WHO camera + local face + BLE experiment), `hardware/cad/`, `hardware/pcb/`, `assets/`, `docs/`.

## Team & license

Project team: 谭博文 (lead, product/software integration), 杨子路 (hardware/debugging), 闵睿 (pharmacy info/structure), 李奕萱 (user research/roadshow/process). Built for the 2026 Future Technology College hard-tech product innovation camp.

Original code/docs: **MIT License** ([LICENSE](LICENSE)). Third-party components/dependencies keep their licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Contributions welcome—please read [CONTRIBUTING.md](CONTRIBUTING.md) and never submit secrets or real patient data.
