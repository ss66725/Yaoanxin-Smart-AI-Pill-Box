#include "camera_preview.hpp"

#include "esp_camera.h"
#include "esp_http_server.h"
#include "esp_log.h"

static const char *TAG = "CAM_PREVIEW";

static esp_err_t frame_rgb565_handler(httpd_req_t *req)
{
    camera_fb_t *fb = esp_camera_fb_get();
    if (!fb) {
        ESP_LOGW(TAG, "no camera frame available");
        return httpd_resp_send_500(req);
    }
    httpd_resp_set_type(req, "application/octet-stream");
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    httpd_resp_set_hdr(req, "X-Width", "240");
    httpd_resp_set_hdr(req, "X-Height", "240");
    httpd_resp_set_hdr(req, "X-Pixel-Format", "RGB565BE");
    esp_err_t ret = httpd_resp_send(req, reinterpret_cast<const char *>(fb->buf), fb->len);
    esp_camera_fb_return(fb);
    return ret;
}

static esp_err_t status_handler(httpd_req_t *req)
{
    httpd_resp_set_type(req, "text/plain; charset=utf-8");
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    return httpd_resp_sendstr(req, "ok; frame=/frame.rgb565; 240x240 RGB565BE\n");
}

void camera_preview_start()
{
    httpd_handle_t server = nullptr;
    httpd_config_t config = HTTPD_DEFAULT_CONFIG();
    config.server_port = 8080;
    config.max_uri_handlers = 4;
    config.stack_size = 4096;
    config.lru_purge_enable = true;
    esp_err_t err = httpd_start(&server, &config);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "httpd_start failed: %s", esp_err_to_name(err));
        return;
    }
    httpd_uri_t frame_uri = {};
    frame_uri.uri = "/frame.rgb565";
    frame_uri.method = HTTP_GET;
    frame_uri.handler = frame_rgb565_handler;
    err = httpd_register_uri_handler(server, &frame_uri);
    if (err == ESP_OK) {
        httpd_uri_t status_uri = {};
        status_uri.uri = "/status";
        status_uri.method = HTTP_GET;
        status_uri.handler = status_handler;
        err = httpd_register_uri_handler(server, &status_uri);
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "httpd_register_uri_handler failed: %s", esp_err_to_name(err));
        httpd_stop(server);
        return;
    }
    ESP_LOGI(TAG, "preview HTTP server started on port 8080: /frame.rgb565");
}
