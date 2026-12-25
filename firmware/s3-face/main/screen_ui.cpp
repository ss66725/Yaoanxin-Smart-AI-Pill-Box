#include "screen_ui.hpp"

#include "bsp/esp-bsp.h"
#include "lvgl.h"
#include "esp_err.h"
#include "esp_log.h"

#include <cstdio>
#include <cstring>

// 自定义粗体字库（who_lcd 组件里编译进来的，和 checkin_app 用的同一套）。
// 20px 行高 22，正好放下两行状态；26px 太占屏，留给顶部 CHECK-IN label。
LV_FONT_DECLARE(montserrat_bold_20);

namespace {

constexpr const char *TAG = "SCREEN_UI";

// 屏幕 240x240；宽度和现有顶部 label 保持一致（240 - 两侧 8px）
constexpr int kBarWidth        = 224;
constexpr int kBarBottomGap    = 4;   // 距离屏幕底部
constexpr int kBarHeightOne    = 28;  // 一行：22px 行高 + 上下边距
constexpr int kBarHeightTwo    = 46;  // 两行：22 + 2 + 16 + 边距
constexpr int kLineTopGap      = 2;   // line1 距容器顶部
constexpr int kLineBottomGap   = 2;   // line2 距容器底部
constexpr int kLineInnerWidth  = kBarWidth - 16; // label 左右留 8px

// 截断上限按 UTF-8 码点算：216px / 20px 粗体约 16~18 个 ASCII 字，留点余量，
// 真超了 LVGL 的 DOTS 模式还会自己加省略号，不会溢出容器。
constexpr size_t kLine1MaxChars = 24;
constexpr size_t kLine2MaxChars = 28;
constexpr size_t kLine1BufSize  = kLine1MaxChars * 4 + 1;
constexpr size_t kLine2BufSize  = kLine2MaxChars * 4 + 1;

// 状态条的全部状态；整个模块只有这一份静态数据（约 200 字节），没有大块 malloc。
struct ScreenBar {
    lv_obj_t *panel = nullptr;  // 底部容器
    lv_obj_t *line1 = nullptr;  // 主行，20px 粗体白字
    lv_obj_t *line2 = nullptr;  // 副行，14px 白字，空串时隐藏
    int lines = 0;              // 当前行数（1/2），用来避免重复改高度
    char last1[kLine1BufSize] = {0}; // 上一次写进 label 的文本（供 tick 自愈比对）
    char last2[kLine2BufSize] = {0};
    bool servo[3] = {false, false, false}; // 三仓开合，给 set_servo 拼符号
};

ScreenBar s_bar;

// 把 src 复制成最多 max_cps 个 UTF-8 码点的一行文字：
//   - nullptr 当空串；
//   - 换行/回车/制表符压成空格（状态条最多两行，绝不让一段文本撑成四行）；
//   - 按码点截断，不会把多字节字符切成半个（以后换 CJK 字库也不会出现乱码）；
//   - 去掉首尾空格。
void copy_line(char *dst, size_t dst_size, const char *src, size_t max_cps)
{
    if (dst == nullptr || dst_size == 0) {
        return;
    }
    size_t out = 0;
    size_t cps = 0;
    size_t i = 0;
    if (src != nullptr) {
        while (src[i] != '\0' && cps < max_cps) {
            const unsigned char c = static_cast<unsigned char>(src[i]);
            size_t len = 1;
            if ((c & 0xF8) == 0xF0) {
                len = 4;
            } else if ((c & 0xF0) == 0xE0) {
                len = 3;
            } else if ((c & 0xE0) == 0xC0) {
                len = 2;
            }
            // 源串末尾不完整的多字节序列直接丢掉
            bool complete = true;
            for (size_t k = 1; k < len; k++) {
                if (src[i + k] == '\0') {
                    complete = false;
                    break;
                }
            }
            if (!complete) {
                break;
            }
            if (len == 1 && (c == '\n' || c == '\r' || c == '\t')) {
                if (cps == 0) { // 行首的空白不要
                    i += len;
                    continue;
                }
                if (out + 2 > dst_size) {
                    break;
                }
                dst[out++] = ' ';
            } else if (out + len + 1 > dst_size) {
                break;
            } else {
                std::memcpy(dst + out, src + i, len);
                out += len;
            }
            i += len;
            cps++;
        }
    }
    dst[out] = '\0';
    while (out > 0 && dst[out - 1] == ' ') {
        dst[--out] = '\0';
    }
}

// 调用者必须已经持有 LVGL 锁。只改文本/可见性/高度，绝不重建对象。
void apply_lines_locked(const char *text1, const char *text2)
{
    const bool two = (text2 != nullptr && text2[0] != '\0');

    lv_label_set_text(s_bar.line1, text1);
    lv_label_set_text(s_bar.line2, two ? text2 : "");
    lv_obj_set_hidden(s_bar.line2, !two); // 只有一行时把副行藏起来，不留空行

    const int height = two ? kBarHeightTwo : kBarHeightOne;
    const int lines = two ? 2 : 1;
    if (s_bar.lines != lines) {
        s_bar.lines = lines;
        lv_obj_set_height(s_bar.panel, height);
        lv_obj_align(s_bar.panel, LV_ALIGN_BOTTOM_MID, 0, -kBarBottomGap);
    }
}

// 调用者必须已经持有 LVGL 锁
lv_obj_t *make_line_label(lv_obj_t *parent, const lv_font_t *font)
{
    lv_obj_t *label = lv_label_create(parent);
    if (label == nullptr) {
        return nullptr;
    }
    lv_obj_set_style_text_font(label, font, LV_PART_MAIN);
    // 白字：0xFFFF，面板字节序反了也还是白（黑底 0x0000 同理，和现有 label 一致）
    lv_obj_set_style_text_color(label, lv_color_white(), LV_PART_MAIN);
    lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_CENTER, LV_PART_MAIN);
    lv_obj_set_width(label, kLineInnerWidth);
    lv_label_set_long_mode(label, LV_LABEL_LONG_MODE_DOTS); // 超宽自动省略号，不溢出
    lv_label_set_text(label, "");
    return label;
}

// 调用者必须已经持有 LVGL 锁
esp_err_t create_bar_locked(void)
{
    lv_obj_t *panel = lv_obj_create(lv_screen_active());
    if (panel == nullptr) {
        return ESP_ERR_NO_MEM;
    }
    lv_obj_set_scrollable(panel, false);
    lv_obj_set_clickable(panel, false);
    lv_obj_set_style_bg_color(panel, lv_color_black(), LV_PART_MAIN);
    lv_obj_set_style_bg_opa(panel, LV_OPA_50, LV_PART_MAIN); // 半透明黑底，不挡摄像头画面
    lv_obj_set_style_border_width(panel, 0, LV_PART_MAIN);
    lv_obj_set_style_pad_all(panel, 0, LV_PART_MAIN);
    lv_obj_set_style_radius(panel, 4, LV_PART_MAIN);
    lv_obj_set_width(panel, kBarWidth);
    lv_obj_set_height(panel, kBarHeightOne);

    lv_obj_t *line1 = make_line_label(panel, &montserrat_bold_20);
    lv_obj_t *line2 = make_line_label(panel, &lv_font_montserrat_14);
    if (line1 == nullptr || line2 == nullptr) {
        lv_obj_del(panel); // 半成品不留屏幕上（子对象会被一起删掉）
        return ESP_ERR_NO_MEM;
    }
    lv_obj_align(line1, LV_ALIGN_TOP_MID, 0, kLineTopGap);
    lv_obj_align(line2, LV_ALIGN_BOTTOM_MID, 0, -kLineBottomGap);

    s_bar.panel = panel;
    s_bar.line1 = line1;
    s_bar.line2 = line2;
    s_bar.lines = 0; // 强制 apply_lines_locked 重新算高度

    apply_lines_locked("MEDBOX READY", nullptr);
    lv_obj_align(panel, LV_ALIGN_BOTTOM_MID, 0, -kBarBottomGap);

    std::snprintf(s_bar.last1, sizeof(s_bar.last1), "%s", "MEDBOX READY");
    s_bar.last2[0] = '\0';
    return ESP_OK;
}

} // namespace

esp_err_t screen_ui_init(void)
{
    if (s_bar.panel != nullptr) {
        return ESP_OK; // 幂等：第二次调用不重复建对象
    }
    if (!bsp_display_lock(0)) {
        // LVGL / esp_lvgl_port 还没起来：只报告，不 abort
        ESP_LOGE(TAG, "LVGL not ready (bsp_display_lock failed), status bar skipped");
        return ESP_ERR_INVALID_STATE;
    }

    esp_err_t err = ESP_OK;
    if (s_bar.panel != nullptr) { // 两个任务同时 init
        err = ESP_OK;
    } else {
        err = create_bar_locked();
    }
    bsp_display_unlock();

    if (err == ESP_OK) {
        ESP_LOGI(TAG, "bottom status bar ready (%dpx wide, up to 2 lines)", kBarWidth);
    } else {
        ESP_LOGE(TAG, "create bottom status bar failed: %s", esp_err_to_name(err));
    }
    return err;
}

void screen_ui_update(const char *line1, const char *line2)
{
    if (s_bar.panel == nullptr) { // 没 init 就调：只打日志，不 abort、不影响现有 label
        ESP_LOGW(TAG, "screen_ui_update() before screen_ui_init(), dropped");
        return;
    }

    char text1[kLine1BufSize];
    char text2[kLine2BufSize];
    copy_line(text1, sizeof(text1), line1, kLine1MaxChars);
    copy_line(text2, sizeof(text2), line2, kLine2MaxChars);

    if (!bsp_display_lock(0)) {
        ESP_LOGW(TAG, "bsp_display_lock timeout, dropped");
        return;
    }
    apply_lines_locked(text1, text2);
    std::snprintf(s_bar.last1, sizeof(s_bar.last1), "%s", text1);
    std::snprintf(s_bar.last2, sizeof(s_bar.last2), "%s", text2);
    bsp_display_unlock();
}

void screen_ui_set_medicine(const char *name, const char *time_text)
{
    char line1[kLine1BufSize];
    const char *n = (name != nullptr && name[0] != '\0') ? name : "NO MED";
    std::snprintf(line1, sizeof(line1), "%s", n);
    screen_ui_update(line1, time_text); // time_text 空指针/空串 => 只显示一行
}

void screen_ui_set_environment(bool valid, float temp_c, float humidity_pct, bool alert)
{
    char line1[kLine1BufSize];
    const char *line2 = nullptr;
    if (!valid) {
        std::snprintf(line1, sizeof(line1), "ENV -- --");
        line2 = "NO DHT11";
    } else {
        // 例："24.0C 50%"。° 在 Montserrat 里有，但为了和需求文案一致这里用纯 ASCII C
        std::snprintf(line1, sizeof(line1), "%4.1fC %3.0f%%", static_cast<double>(temp_c),
                      static_cast<double>(humidity_pct));
        line2 = alert ? "ENV ALERT!" : nullptr;
    }
    screen_ui_update(line1, line2);
}

void screen_ui_set_voice(const char *state)
{
    char line1[kLine1BufSize];
    const char *s = (state != nullptr && state[0] != '\0') ? state : "IDLE";
    std::snprintf(line1, sizeof(line1), "VOICE %s", s);
    screen_ui_update(line1, nullptr);
}

void screen_ui_set_servo(int slot, bool open)
{
    if (slot < 1 || slot > 3) {
        return; // 越界直接忽略，不改屏幕
    }
    s_bar.servo[slot - 1] = open;

    // • = U+2022（Montserrat 自带），- = 关；字体里没有 ○/●，所以不用它们
    const char *left = s_bar.servo[0] ? "\u2022" : "-";
    const char *mid = s_bar.servo[1] ? "\u2022" : "-";
    const char *right = s_bar.servo[2] ? "\u2022" : "-";
    char line2[kLine2BufSize];
    std::snprintf(line2, sizeof(line2), "L%s M%s R%s", left, mid, right);
    screen_ui_update("DRAWER", line2);
}

void screen_ui_tick(void)
{
    if (s_bar.panel == nullptr) {
        return;
    }
    if (!bsp_display_lock(0)) {
        return;
    }
    const char *shown1 = lv_label_get_text(s_bar.line1);
    const char *shown2 = lv_label_get_text(s_bar.line2);
    bool mismatch = (shown1 == nullptr) || (std::strcmp(shown1, s_bar.last1) != 0);
    if (s_bar.last2[0] != '\0') {
        mismatch = mismatch || (shown2 == nullptr) || (std::strcmp(shown2, s_bar.last2) != 0);
    }
    if (mismatch) {
        // 只重贴文本，不重建对象：方便外部把 label 文本改乱后再拉回状态条的最近值
        apply_lines_locked(s_bar.last1, s_bar.last2);
    }
    bsp_display_unlock();
}
