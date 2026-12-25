#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Start the NimBLE-based Medbox-S3 peripheral:
//   service  0xFFF0
//   0xFFF1   Device Info       READ   (UTF-8 JSON)
//   0xFFF2   Time Sync         WRITE  (epoch seconds, optional "TIME " prefix)
//   0xFFF3   Event Log         READ + NOTIFY (UTF-8 JSON, latest face event)
// M1 skeleton: GATT is unencrypted and only the latest event is kept. Production
// pairing/security and an offline event queue are later milestones.
void ble_service_start(void);

// Queue/report a recognized face event. Current M1 keeps the latest event and
// notifies the connected phone if subscribed; otherwise it can be read later.
void ble_report_face(int face_id, const char *name, float similarity);

void ble_log_status(void);

#ifdef __cplusplus
}
#endif
