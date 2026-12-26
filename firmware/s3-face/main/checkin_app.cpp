#include "checkin_app.hpp"
#include "who_yield2idle.hpp"
#include "who_lvgl_utils.hpp"
#include "human_face_detect.hpp"
#include "human_face_recognition.hpp"
#include "bsp/esp-bsp.h"
#include "esp_camera.h"
#include "checkin_net.hpp"
#include "medbox_board.hpp"
#include "ui_screen.hpp"
#include "esp_log.h"
#include <cstdio>
#include <cstring>
#include <functional>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <freertos/event_groups.h>

LV_FONT_DECLARE(montserrat_bold_26);

namespace who {
namespace app {

static const char *TAG = "CHECKIN";


// Diagnostic only: 's' over the USB-Serial-JTAG console dumps the latest legacy
// camera frame as base64 RGB565 so the host can verify the actual image. This
// does not affect check-in state or store the image anywhere on the device.
static void dump_camera_frame_b64()
{
    camera_fb_t *fb = esp_camera_fb_get();
    if (!fb) {
        ESP_LOGE(TAG, "frame dump: esp_camera_fb_get failed");
        return;
    }
    printf("\n---BEGIN-FRAME---\n");
    printf("W:%u H:%u LEN:%u FMT:%d\n", (unsigned)fb->width, (unsigned)fb->height, (unsigned)fb->len, (int)fb->format);
    static const char b64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const uint8_t *data = fb->buf;
    size_t len = fb->len;
    char line[80];
    int col = 0;
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = (uint32_t)data[i] << 16;
        int n = 1;
        if (i + 1 < len) { v |= (uint32_t)data[i + 1] << 8; n++; }
        if (i + 2 < len) { v |= (uint32_t)data[i + 2]; n++; }
        line[col++] = b64[(v >> 18) & 0x3f];
        line[col++] = b64[(v >> 12) & 0x3f];
        line[col++] = (n >= 2) ? b64[(v >> 6) & 0x3f] : '=';
        line[col++] = (n >= 3) ? b64[v & 0x3f] : '=';
        if (col >= 76) { line[col] = '\n'; fwrite(line, 1, col + 1, stdout); col = 0; }
    }
    if (col) { line[col] = '\n'; fwrite(line, 1, col + 1, stdout); }
    printf("---END-FRAME---\n");
    fflush(stdout);
    esp_camera_fb_return(fb);
}

// Change these labels to the names of the people you enroll (ID 1, 2, ...).
// Keep them ASCII/pinyin: the built-in LVGL font is Montserrat (no Chinese glyphs).
static const char *name_for_id(int id)
{
    static const char *names[] = {"TAN BOWEN", "USER 2", "USER 3", "USER 4", "USER 5"};
    if (id >= 1 && id <= 5) {
        return names[id - 1];
    }
    return "USER";
}

WhoCheckinApp::WhoCheckinApp(frame_cap::WhoFrameCap *frame_cap) : WhoRecognitionAppBase(frame_cap)
{
    char db_path[64];
#if CONFIG_DB_FATFS_FLASH
    snprintf(db_path, sizeof(db_path), "%s/face.db", CONFIG_SPIFLASH_MOUNT_POINT);
#elif CONFIG_DB_SPIFFS
    snprintf(db_path, sizeof(db_path), "%s/face.db", CONFIG_BSP_SPIFFS_MOUNT_POINT);
#else
    snprintf(db_path, sizeof(db_path), "%s/face.db", CONFIG_BSP_SD_MOUNT_POINT);
#endif
    m_recognition->set_recognizer(new HumanFaceRecognizer(
        db_path, static_cast<HumanFaceFeat::model_type_t>(CONFIG_DEFAULT_HUMAN_FACE_FEAT_MODEL), false));
    m_recognition->set_detect_model(
        new HumanFaceDetect(static_cast<HumanFaceDetect::model_type_t>(CONFIG_DEFAULT_HUMAN_FACE_DETECT_MODEL), false));

    auto recognition_task = m_recognition->get_recognition_task();
    recognition_task->set_recognition_result_cb(
        std::bind(&WhoCheckinApp::recognition_result_cb, this, std::placeholders::_1));
}

bool WhoCheckinApp::run()
{
    bool ret = WhoYield2Idle::get_instance()->run();
    for (const auto &frame_cap_node : m_frame_cap->get_all_nodes()) {
        ret &= frame_cap_node->run(4096, 2, 0);
    }
    ret &= m_recognition->get_detect_task()->run(3584, 2, 1);
    ret &= m_recognition->get_recognition_task()->run(3584, 2, 1);

    xTaskCreate(auto_task, "checkin_auto", 4096, this, 2, nullptr);
    xTaskCreate(serial_task, "checkin_serial", 4096, this, 2, nullptr);
    return ret;
}

void WhoCheckinApp::set_event(EventBits_t bit)
{
    auto *task = m_recognition->get_recognition_task();
    if (task->is_active()) {
        xEventGroupSetBits(task->get_event_group(), bit);
    }
}

void WhoCheckinApp::auto_loop()
{
    while (true) {
        vTaskDelay(pdMS_TO_TICKS(3000));
        if (m_auto_mode) {
            set_event(recognition::WhoRecognitionCore::RECOGNIZE);
        }
    }
}

void WhoCheckinApp::serial_loop()
{
    ESP_LOGI(TAG, "Commands: e=enroll, r=recognize, d=delete last, a=auto on, h=help");
    while (true) {
        int c = getchar();
        if (c == EOF) {
            vTaskDelay(pdMS_TO_TICKS(50));
            continue;
        }
        switch (c) {
        case 'e':
            set_auto_mode(false);
            set_event(recognition::WhoRecognitionCore::ENROLL);
            ESP_LOGI(TAG, "ENROLL requested; look at the camera, then send 'a' to resume auto");
            break;
        case 'r':
            set_event(recognition::WhoRecognitionCore::RECOGNIZE);
            ESP_LOGI(TAG, "RECOGNIZE requested");
            break;
        case 'd':
            set_auto_mode(false);
            set_event(recognition::WhoRecognitionCore::DELETE);
            ESP_LOGI(TAG, "DELETE last feature requested");
            break;
        case 'a':
            set_auto_mode(true);
            ESP_LOGI(TAG, "Auto recognition ON");
            break;
        case 'h':
            ESP_LOGI(TAG, "e=enroll r=recognize d=delete a=auto s=frame t=net test i=status");
            ESP_LOGI(TAG, "1/2/3=servo, k=confirm, v=voice, T=status, B=beep, b=tone, m=loopback");
            break;
        case 'i':
            checkin_net_log_status();
            break;
        case 'x': {
            // 串口直接设舵机角度（不经过网关）：x<slot> <angle>，例如 x1 110
            char line[32] = {};
            int n = 0;
            int c2 = EOF;
            while ((c2 = getchar()) != EOF && c2 != '\n' && n < (int)sizeof(line) - 1) {
                if (c2 != '\r') line[n++] = (char)c2;
            }
            line[n] = '\0';
            int slot = 0;
            float angle = 0;
            if (sscanf(line, "%d %f", &slot, &angle) == 2) {
                ESP_LOGI(TAG, "serial set servo: slot=%d angle=%.0f", slot, (double)angle);
                medbox_board_servo_set_angle(slot, angle);
            } else {
                ESP_LOGW(TAG, "bad serial servo cmd process; use x<slot> <angle>, e.g. x1 110");
            }
            break;
        }

        case '1':
        case '2':
        case '3':
            medbox_board_servo_toggle(c - '0');
            break;
        case 'k':
            medbox_board_confirm_taken();
            break;
        case 'v':
            ESP_LOGI(TAG, "voice toggle (same as touch)");
            medbox_board_voice_touch();
            break;
        case 'T':
            medbox_board_print_status();
            break;
        case 'B':
            medbox_board_beep_alert();
            break;
        case 'L':
            // 录 3 秒再用喇叭原样回放（麦克风+功放自检，不经网关）
            medbox_board_loopback(3000);
            break;
        case 'Q':
            // 纯音 1kHz 1 秒（只测功放）
            medbox_board_tone(1000, 1000);
            break;
        case 'b':
            medbox_board_test_tone();
            break;
        case 'm':
            medbox_board_test_loopback();
            break;
        case 't':
            ESP_LOGI(TAG, "network test event");
            checkin_net_report_face(1, name_for_id(1), 0.99f);
            break;
        case 's':
            set_auto_mode(false);
            ESP_LOGI(TAG, "FRAME DUMP requested");
            dump_camera_frame_b64();
            break;
        default:
            break;
        }
    }
}

void WhoCheckinApp::auto_task(void *arg)
{
    static_cast<WhoCheckinApp *>(arg)->auto_loop();
}

void WhoCheckinApp::serial_task(void *arg)
{
    static_cast<WhoCheckinApp *>(arg)->serial_loop();
}

void WhoCheckinApp::show(const std::string &text)
{
    // 屏幕只显示一行文字（240x240 文字 UI，不再全屏刷摄像头帧）。
    std::string one_line = text;
    for (char &c : one_line) {
        if (c == 10 || c == 13) c = ' ';
    }
    ui_screen_set_face(one_line.c_str());
}

void WhoCheckinApp::recognition_result_cb(const std::string &result)
{
    ESP_LOGI(TAG, "result: %s", result.c_str());
    char buf[160];
    int id = 0;
    float sim = 0.0f;

    if (std::sscanf(result.c_str(), "id: %d, sim: %f", &id, &sim) == 2) {
        // This is a check-in reminder, not an access-control decision.
        snprintf(buf, sizeof(buf), "CHECK-IN OK\n%s\nID %d  SIM %.2f", name_for_id(id), id, sim);
        show(buf);
        checkin_net_report_face(id, name_for_id(id), sim);
    } else if (result == "who?") {
        show("UNKNOWN\nPLEASE ENROLL\n(send e in serial)");
    } else if (std::strstr(result.c_str(), "enrolled")) {
        std::sscanf(result.c_str(), "id: %d", &id);
        snprintf(buf, sizeof(buf), "ENROLLED\n%s\nID %d\nsend a to auto", name_for_id(id), id);
        show(buf);
    } else if (std::strstr(result.c_str(), "deleted")) {
        std::sscanf(result.c_str(), "id: %d", &id);
        snprintf(buf, sizeof(buf), "DELETED\nID %d", id);
        show(buf);
    } else if (std::strstr(result.c_str(), "Failed")) {
        show("FAILED\nPLEASE TRY AGAIN");
    } else {
        show(result);
    }
}

} // namespace app
} // namespace who
