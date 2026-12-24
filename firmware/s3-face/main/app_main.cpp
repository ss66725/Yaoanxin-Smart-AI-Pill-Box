#include "frame_cap_pipeline.hpp"
#include "checkin_app.hpp"
#include "who_spiflash_fatfs.hpp"
#include "ble_service.h"
#include "link_mode.hpp"
#include "checkin_net.hpp"
#include "camera_preview.hpp"

using namespace who::frame_cap;
using namespace who::app;

extern "C" void app_main(void)
{
    vTaskPrioritySet(xTaskGetCurrentTaskHandle(), 5);
    // WiFi and BLE are mutually exclusive (time-sliced across boots): only one
    // radio stack is initialized per boot, so camera/face keep running without
    // WiFi+BLE/HTTP internal-SRAM peaks. Switch with serial `w` / `b`; the
    // choice is persisted in NVS and takes effect after a clean restart.
    const LinkMode mode = link_mode_init();
    if (mode == LinkMode::Wifi) {
        checkin_net_start();
    } else {
        ble_service_start();
    }
#if CONFIG_DB_FATFS_FLASH
    ESP_ERROR_CHECK(spiflash_fatfs_mount());
#elif CONFIG_DB_SPIFFS
    ESP_ERROR_CHECK(bsp_spiffs_mount());
#endif
#if CONFIG_DB_FATFS_SDCARD || CONFIG_HUMAN_FACE_DETECT_MODEL_IN_SDCARD || CONFIG_HUMAN_FACE_FEAT_MODEL_IN_SDCARD
    ESP_ERROR_CHECK(bsp_sdcard_mount());
#endif

#if CONFIG_IDF_TARGET_ESP32S3
    auto frame_cap = get_dvp_frame_cap_pipeline();
#elif CONFIG_IDF_TARGET_ESP32P4
    auto frame_cap = get_mipi_csi_frame_cap_pipeline();
#endif
    if (mode == LinkMode::Wifi) {
        camera_preview_start();
    }
    auto checkin_app = new WhoCheckinApp(frame_cap);
    checkin_app->run();
}
