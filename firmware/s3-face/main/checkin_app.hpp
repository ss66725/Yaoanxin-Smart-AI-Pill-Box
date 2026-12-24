#pragma once

#include "who_recognition_app_base.hpp"
#include "who_frame_lcd_disp.hpp"
#include <atomic>
#include <string>

namespace who {
namespace app {

// Face check-in demo: live camera + "CHECK-IN OK / name" label.
// It only reminds who is taking medicine; it never opens the pillbox.
class WhoCheckinApp : public WhoRecognitionAppBase {
public:
    explicit WhoCheckinApp(frame_cap::WhoFrameCap *frame_cap);
    ~WhoCheckinApp() override = default;

    bool run() override;

    // Called by the serial command task.
    void set_auto_mode(bool on) { m_auto_mode = on; }
    void set_event(EventBits_t bit);

private:
    void recognition_result_cb(const std::string &result);
    void show(const std::string &text);
    void auto_loop();
    void serial_loop();
    static void auto_task(void *arg);
    static void serial_task(void *arg);

    lcd_disp::WhoFrameLCDDisp *m_lcd_disp;
    lv_obj_t *m_label;
    std::atomic<bool> m_auto_mode{true};
};

} // namespace app
} // namespace who
