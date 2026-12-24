#pragma once

// Starts a small HTTP server on port 8080 for the PC gateway:
//   GET /frame.rgb565 -> one 240x240 RGB565 big-endian frame (115200 bytes)
// It uses the same OV3660 / legacy esp32-camera driver as face recognition, so
// there is no second camera initialization and no LCD dependency.
void camera_preview_start();
