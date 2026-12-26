#include "frame_cap_pipeline.hpp"
#include "esp_video_init.h"
#include "video_capture.hpp"
#include "bsp/esp-bsp.h"
#include "who_frame_cap_node.hpp"
#include "esp_camera.h"
#include "esp_timer.h"
#include "driver/ledc.h"

using namespace who::frame_cap;

// num of frames the model take to get result
#define MODEL_TIME 3

// The size of the fb_count and ringbuf_len must be big enough. If you have no idea how to set them, try with 5 and
// larger.
#if CONFIG_IDF_TARGET_ESP32S3
// esp_video/esp_cam_sensor 2.7 still truncates OV3660 DVP frames to one DMA half
// (RX:115200-14400 / RX:614400-15360). The legacy esp32-camera driver is the
// known-working OV3660 capture path on ESP32-S3, so feed its RGB565 frames into
// the same ESP-WHO WhoFrameCap pipeline via this small fetch node.
class LegacyCameraFetchNode final : public WhoFrameCapNode {
public:
    LegacyCameraFetchNode() : WhoFrameCapNode("LegacyCamFetch", 2, true) {}
    uint16_t get_fb_width() override { return 240; }
    uint16_t get_fb_height() override { return 240; }
    std::string get_type() override { return "LegacyCamFetch"; }

private:
    struct LegacyFrame : public VideoCapture::Frame {
        camera_fb_t *camera_fb;
    };

    static void return_legacy_frame(VideoCapture::Frame *fb)
    {
        auto *lf = static_cast<LegacyFrame *>(fb);
        if (lf) {
            esp_camera_fb_return(lf->camera_fb);
            delete lf;
        }
    }

    VideoCapture::Frame *process(VideoCapture::Frame *) override
    {
        camera_fb_t *cfb = esp_camera_fb_get();
        if (!cfb) {
            ESP_LOGE("LegacyCamFetch", "esp_camera_fb_get failed");
            return nullptr;
        }
        auto *frame = new LegacyFrame{};
        frame->data = cfb->buf;
        frame->size = cfb->len;
        frame->width = cfb->width;
        frame->height = cfb->height;
        frame->pixel_format = V4L2_PIX_FMT_RGB565X; // OV3660 legacy output is RGB565 big-endian
        frame->timestamp = esp_timer_get_time();
        frame->camera_fb = cfb;
        return frame;
    }

    void update_ringbuf(VideoCapture::Frame *fb) override
    {
        if (m_cam_fbs.full()) {
            return_legacy_frame(m_cam_fbs.pop());
        }
        m_cam_fbs.push(fb);
    }
};

WhoFrameCap *get_dvp_frame_cap_pipeline()
{
    camera_config_t config = {};
    config.pin_pwdn = -1;
    config.pin_reset = BSP_CAMERA_RST;
    config.pin_xclk = BSP_CAMERA_GPIO_XCLK;
    config.pin_sccb_sda = 4;
    config.pin_sccb_scl = 5;
    config.pin_d0 = BSP_CAMERA_D0;
    config.pin_d1 = BSP_CAMERA_D1;
    config.pin_d2 = BSP_CAMERA_D2;
    config.pin_d3 = BSP_CAMERA_D3;
    config.pin_d4 = BSP_CAMERA_D4;
    config.pin_d5 = BSP_CAMERA_D5;
    config.pin_d6 = BSP_CAMERA_D6;
    config.pin_d7 = BSP_CAMERA_D7;
    config.pin_vsync = BSP_CAMERA_VSYNC;
    config.pin_href = BSP_CAMERA_HSYNC;
    config.pin_pclk = BSP_CAMERA_PCLK;
    config.xclk_freq_hz = 20000000;
    // 避开 BSP 背光（LEDC_TIMER_0/CH1）和三路舵机（LEDC_TIMER_2/CH3-5）：
    // 相机 XCLK 用 TIMER_3，否则屏幕初始化会把 XCLK 从 20MHz 改到 5kHz（实测 EV-VSYNC-OVF）。
    config.ledc_timer = LEDC_TIMER_1;
    config.ledc_channel = LEDC_CHANNEL_0;
    config.pixel_format = PIXFORMAT_RGB565;
    config.frame_size = FRAMESIZE_240X240;
    config.jpeg_quality = 12;
    config.fb_count = 4;
    config.fb_location = CAMERA_FB_IN_PSRAM;
    config.grab_mode = CAMERA_GRAB_LATEST;
    config.sccb_i2c_port = -1;

    esp_err_t err = esp_camera_init(&config);
    ESP_LOGI("LegacyCam", "esp_camera_init=%d (%s)", err, esp_err_to_name(err));
    ESP_ERROR_CHECK(err);

    auto frame_cap = new WhoFrameCap();
    frame_cap->add_node<LegacyCameraFetchNode>();
    return frame_cap;
}
#elif CONFIG_IDF_TARGET_ESP32P4
WhoFrameCap *get_mipi_csi_frame_cap_pipeline()
{
    esp_log_level_set("ISP_AWB", ESP_LOG_ERROR);
    bsp_camera_cfg_t cam_cfg{};
    ESP_ERROR_CHECK(bsp_camera_start(&cam_cfg));

    auto cap = new VideoCapture();
    auto cfg =
        VideoCapture::Config(ESP_VIDEO_MIPI_CSI_DEVICE_NAME, V4L2_PIX_FMT_RGB565, MODEL_TIME + 3).set_hflip(true);
    cap->init(cfg);
    cap->start();

    auto frame_cap = new WhoFrameCap();
    frame_cap->add_node<WhoFetchNode>("FrameCapFetch", cap);
    return frame_cap;
}
#endif

#if CONFIG_ESP_VIDEO_ENABLE_USB_UVC_VIDEO_DEVICE
WhoFrameCap *get_uvc_frame_cap_pipeline()
{
    esp_video_init_usb_uvc_config_t usb_uvc_cfg = {
        .uvc =
            {
                .uvc_dev_num = 1,
                .task_stack = 4096,
                .task_priority = 10,
                .task_affinity = -1,
            },
        .usb =
            {
                .init_usb_host_lib = true,
                .peripheral_map = 0x00,
                .task_stack = 4096,
                .task_priority = 11,
                .task_affinity = -1,
            },
    };
    esp_video_init_config_t video_cfg = {};
    video_cfg.usb_uvc = &usb_uvc_cfg;
    esp_video_init(&video_cfg);

    auto cap = new VideoCapture();
    auto cfg = VideoCapture::Config(ESP_VIDEO_USB_UVC_NAME(0), V4L2_PIX_FMT_JPEG, 4).set_uvc_config({640, 480, 30});
    cap->init(cfg);
    cap->start();

    auto frame_cap = new WhoFrameCap();
    // The ringbuf_len of FetchNode equals cam_fb_count - 2, the ringbuf_len of FetchNode should take care of the
    // process time of the following Node. For example, if the DecodeNode takes 2 frame to decode, then the
    // FetchNode ringbuf_len is at least 2, and the fb_count of the cam is at least 4.
    frame_cap->add_node<WhoFetchNode>("FrameCapFetch", cap, false);
    // The DecodeNode ringbuf_len relies on the following PPAResizeNode process time, the time of data transfer.
    frame_cap->add_node<WhoDecodeNode>("FrameCapDecode", dl::image::DL_IMAGE_PIX_TYPE_RGB565LE, 2, false);
    // The ppa resized fb will display on lcd, if you want to make sure the displayed detection result is synced with
    // the frame, the ringbuf size must be big enough to cover the process time from now to the the detection result is
    // ready.
    frame_cap->add_node<WhoPPAResizeNode>(
        "FrameCapPPAResize", 800, 600, dl::image::DL_IMAGE_PIX_TYPE_RGB565LE, MODEL_TIME + 1);
    return frame_cap;
}
#endif
