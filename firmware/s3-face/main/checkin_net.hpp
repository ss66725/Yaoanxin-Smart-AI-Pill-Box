#pragma once

// Connects the ESP32-S3 as a WiFi STA to the configured 2.4 GHz phone hotspot
// (credentials/gateway URL are in checkin_net.cpp) and exposes the current IP
// through logs. The PC runs medbox-gateway on the same hotspot. This is the
// WiFi/HTTP path used by the camera preview + cloud-facing agent.
void checkin_net_start();

// Send one face recognition check-in to the PC gateway. Blocks for the HTTP
// request (short timeout) and throttles repeated reports of the same ID.
void checkin_net_report_face(int face_id, const char *name, float similarity);

// Log the STA SSID / board IP / gateway URL for diagnostics.
void checkin_net_log_status();
