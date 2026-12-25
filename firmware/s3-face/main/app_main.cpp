#include "frame_cap_pipeline.hpp"
#include "checkin_app.hpp"
#include "who_spiflash_fatfs.hpp"
#include "checkin_net.hpp"
#include "camera_preview.hpp"
#include "medbox_board.hpp"
#include "ui_screen.hpp"

using namespace who::frame_cap;
using namespace who::app;

extern "C" void app_main(void)
{
    vTaskPrioritySet(xTaskGetCurrentTaskHandle(), 5);
    // WiFi-only build for the stable demo baseline. The BLE experiment is
    // archived under ../archive_ble and is intentionally not linked here.
    checkin_net_start();
#if CONFIG_DB_FATFS_FLASH
    ESP_ERROR_CHECK(spiflash_fatfs_mount());
#elif CONFIG_DB_SPIFFS
    ESP_ERROR_CHECK(bsp_spiffs_mount());
#endif
#if CONFIG_DB_FATFS_SDCARD || CONFIG_HUMAN_FACE_DETECT_MODEL_IN_SDCARD || CONFIG_HUMAN_FACE_FEAT_MODEL_IN_SDCARD
    ESP_ERROR_CHECK(bsp_sdcard_mount());
#endif

    // 1.3" OLED 文字屏（I2C，SCL=47 / SDA=21）。SPI 的 ST7789 已停用，
    // 不再有 SPI3/GDMA 与摄像头争用的问题；初始化失败只影响显示。
    if (!ui_screen_init()) {
        ESP_LOGW("BOARD", "screen init failed; camera/face continue without display");
    }

#if CONFIG_IDF_TARGET_ESP32S3
    auto frame_cap = get_dvp_frame_cap_pipeline();
#elif CONFIG_IDF_TARGET_ESP32P4
    auto frame_cap = get_mipi_csi_frame_cap_pipeline();
#endif
    camera_preview_start();
    // 外设总集成：DHT11/按键/触摸/三路舵机/语音 + 网关命令轮询
    esp_err_t board_err = medbox_board_start(checkin_net_base_url());
    if (board_err != ESP_OK) {
        ESP_LOGE("BOARD", "medbox_board_start failed: %s (camera/face keep running)",
                 esp_err_to_name(board_err));
    }
    auto checkin_app = new WhoCheckinApp(frame_cap);
    checkin_app->run();
}
