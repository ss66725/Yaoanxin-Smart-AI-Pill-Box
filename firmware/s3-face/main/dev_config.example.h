#pragma once
// Copy to dev_config.h (ignored by git) and edit for your own LAN.
// ESP32-S3 only supports 2.4 GHz WiFi. Use a phone 2.4G hotspot or router.
#define MEDBOX_WIFI_SSID "YOUR_2G4_HOTSPOT_SSID"
#define MEDBOX_WIFI_PASSWORD "YOUR_HOTSPOT_PASSWORD"
// PC gateway endpoint that receives face check-in events.
#define MEDBOX_GATEWAY_URL "http://192.168.43.100:8000/api/device/checkin"
#define MEDBOX_DEVICE_ID "medbox-01"
