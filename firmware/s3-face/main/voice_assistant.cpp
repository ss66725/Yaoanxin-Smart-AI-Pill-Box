#include "voice_assistant.hpp"

#include <atomic>
#include <cstdio>
#include <cstring>
#include <cmath>

#include "cJSON.h"
#include "driver/i2s_std.h"  // also pulls in hal/gpio_types.h for gpio_num_t
#include "esp_heap_caps.h"
#include "esp_http_client.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/task.h"

// The team keeps every pin in medbox_hw_config.h. Include it when present so
// the I2S map below can be overridden there later (MEDBOX_PIN_I2S_*); the
// fallbacks are the pins fixed by the wiring plan.
#if defined(__has_include)
#if __has_include("medbox_hw_config.h")
#include "medbox_hw_config.h"
#endif
#endif

#ifndef MEDBOX_PIN_I2S_BCLK
#define MEDBOX_PIN_I2S_BCLK 39
#endif
#ifndef MEDBOX_PIN_I2S_WS
#define MEDBOX_PIN_I2S_WS 40
#endif
#ifndef MEDBOX_PIN_I2S_DOUT
#define MEDBOX_PIN_I2S_DOUT 41
#endif
#ifndef MEDBOX_PIN_I2S_DIN
#define MEDBOX_PIN_I2S_DIN 42
#endif

namespace {

const char *TAG = "VOICE";

// ---------------------------------------------------------------------------
// Audio format: 16 kHz / 16-bit / mono, s16le, little endian.
// ---------------------------------------------------------------------------
constexpr int kSampleRate = 16000;
constexpr int kBytesPerSample = 2;
constexpr int kBytesPerSecond = kSampleRate * kBytesPerSample;
constexpr int kMaxRecordSeconds = 15;
constexpr int kFallbackRecordSeconds = 3;
constexpr size_t kRecordBytes = static_cast<size_t>(kBytesPerSecond) * kMaxRecordSeconds;          // 480000
constexpr size_t kFallbackRecordBytes = static_cast<size_t>(kBytesPerSecond) * kFallbackRecordSeconds; // 96000
constexpr size_t kMinRecordBytes = 8000;      // ~0.25 s, anything shorter is treated as a mis-touch
constexpr size_t kAudioMaxBytes = 4 * 1024 * 1024;
constexpr size_t kUploadChunk = 8192;
constexpr size_t kPlayChunk = 4096;
constexpr size_t kHttpRespMax = 4096;
constexpr size_t kAudioUrlMax = 512;

// ---------------------------------------------------------------------------
// I2S pins (full-duplex pair on one controller).
// ---------------------------------------------------------------------------
constexpr gpio_num_t kPinBclk = static_cast<gpio_num_t>(MEDBOX_PIN_I2S_BCLK);
constexpr gpio_num_t kPinWs = static_cast<gpio_num_t>(MEDBOX_PIN_I2S_WS);
constexpr gpio_num_t kPinDout = static_cast<gpio_num_t>(MEDBOX_PIN_I2S_DOUT);  // MAX98357 DIN
constexpr gpio_num_t kPinDin = static_cast<gpio_num_t>(MEDBOX_PIN_I2S_DIN);    // INMP441 SD (L/R -> GND, left slot)

constexpr const char *kBoundary = "----MedboxVoiceBoundary7f3c";
constexpr const char *kAskPath = "/api/device/voice_ask";

enum VoiceState {
    kIdle = 0,
    kListening,
    kThinking,
    kSpeaking,
    kError,
};

enum VoiceEvent {
    kEventTouch = 0,
    kEventBeep,
    kEventRecordOnly,
};

std::atomic<int> s_state{kIdle};
std::atomic<bool> s_inited{false};
std::atomic<bool> s_stop_requested{false};

i2s_chan_handle_t s_tx = nullptr;
i2s_chan_handle_t s_rx = nullptr;
uint8_t *s_record_buf = nullptr;
size_t s_record_cap = 0;
uint32_t s_record_max_ms = 0;
QueueHandle_t s_evt_queue = nullptr;
TaskHandle_t s_task = nullptr;

char s_gateway[192] = {};
char s_ask_url[224] = {};
char s_http_resp[kHttpRespMax] = {};

const char *state_name(int st)
{
    switch (st) {
    case kListening:
        return "LISTENING";
    case kThinking:
        return "THINKING";
    case kSpeaking:
        return "SPEAKING";
    case kError:
        return "ERROR";
    default:
        return "IDLE";
    }
}

void set_state(int st)
{
    s_state.store(st, std::memory_order_release);
    ESP_LOGI(TAG, "state -> %s", state_name(st));
}

// Every failure ends here: log, flash ERROR briefly, then go back to IDLE so
// the next touch can retry. Never aborts / resets.
void fail(esp_err_t err, const char *what)
{
    ESP_LOGE(TAG, "%s failed: %s", what, esp_err_to_name(err));
    set_state(kError);
    vTaskDelay(pdMS_TO_TICKS(300));
    set_state(kIdle);
}

// ---------------------------------------------------------------------------
// I2S
// ---------------------------------------------------------------------------
esp_err_t i2s_init()
{
    // TX（MAX98357）与 RX（INMP441）各用独立 I2S 控制器，不共享时钟：
    // 之前全双工共用 BCLK/WS 时功放收到的是被麦克风时序牵制的时钟，输出持续杂音。
    i2s_chan_config_t tx_cfg = I2S_CHANNEL_DEFAULT_CONFIG(I2S_NUM_0, I2S_ROLE_MASTER);
    tx_cfg.dma_desc_num = 4;
    tx_cfg.dma_frame_num = 240;
    i2s_chan_config_t rx_cfg = I2S_CHANNEL_DEFAULT_CONFIG(I2S_NUM_1, I2S_ROLE_MASTER);
    rx_cfg.dma_desc_num = 4;
    rx_cfg.dma_frame_num = 240;

    esp_err_t err = i2s_new_channel(&tx_cfg, &s_tx, nullptr);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "i2s_new_channel TX failed: %s", esp_err_to_name(err));
        return err;
    }
    err = i2s_new_channel(&rx_cfg, nullptr, &s_rx);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "i2s_new_channel RX failed: %s", esp_err_to_name(err));
        i2s_del_channel(s_tx); s_tx = nullptr;
        return err;
    }

    i2s_std_config_t tx_std = {};
    tx_std.clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(kSampleRate);
    // STEREO：左右声道各放同一份样本，MAX98357 采任意声道都相同；
    // mono 槽位在 TX 上会让功放收到半空的帧 -> 杂音。
    tx_std.slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_STEREO);
    tx_std.gpio_cfg.mclk = I2S_GPIO_UNUSED;
    tx_std.gpio_cfg.bclk = kPinBclk;
    tx_std.gpio_cfg.ws = kPinWs;
    tx_std.gpio_cfg.dout = kPinDout;
    tx_std.gpio_cfg.din = I2S_GPIO_UNUSED;
    tx_std.gpio_cfg.invert_flags.bclk_inv = false;
    tx_std.gpio_cfg.invert_flags.ws_inv = false;

    i2s_std_config_t rx_std = {};
    rx_std.clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(kSampleRate);
    rx_std.slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_MONO);
    rx_std.gpio_cfg.mclk = I2S_GPIO_UNUSED;
    rx_std.gpio_cfg.bclk = kPinBclk;
    rx_std.gpio_cfg.ws = kPinWs;
    rx_std.gpio_cfg.dout = I2S_GPIO_UNUSED;
    rx_std.gpio_cfg.din = kPinDin;
    rx_std.gpio_cfg.invert_flags.bclk_inv = false;
    rx_std.gpio_cfg.invert_flags.ws_inv = false;

    err = i2s_channel_init_std_mode(s_tx, &tx_std);
    if (err == ESP_OK) err = i2s_channel_init_std_mode(s_rx, &rx_std);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "i2s_channel_init_std_mode failed: %s", esp_err_to_name(err));
        if (s_tx) { i2s_del_channel(s_tx); s_tx = nullptr; }
        if (s_rx) { i2s_del_channel(s_rx); s_rx = nullptr; }
        return err;
    }
    ESP_LOGI(TAG, "I2S TX(I2S0 bclk=%d ws=%d dout=%d, stereo) + RX(I2S1 din=%d, mono) @%d Hz",
             (int)kPinBclk, (int)kPinWs, (int)kPinDout, (int)kPinDin, kSampleRate);
    return ESP_OK;
}

// ---------------------------------------------------------------------------
// Recording
// ---------------------------------------------------------------------------
esp_err_t record_audio(size_t *out_bytes)
{
    *out_bytes = 0;

    // TX is the duplex master: it must run to generate BCLK/WS for the RX
    // slave. It only clocks out silence while we record.
    esp_err_t err = i2s_channel_enable(s_tx);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "enable tx clock failed: %s", esp_err_to_name(err));
        return err;
    }
    err = i2s_channel_enable(s_rx);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "enable rx failed: %s", esp_err_to_name(err));
        i2s_channel_disable(s_tx);
        return err;
    }

    uint8_t chunk[1024];
    size_t total = 0;
    int64_t start_us = esp_timer_get_time();
    err = ESP_OK;

    while (!s_stop_requested.load(std::memory_order_acquire)) {
        uint32_t elapsed_ms = static_cast<uint32_t>((esp_timer_get_time() - start_us) / 1000);
        if (elapsed_ms >= s_record_max_ms) {
            ESP_LOGI(TAG, "record limit %u ms reached", static_cast<unsigned>(s_record_max_ms));
            break;
        }
        size_t got = 0;
        esp_err_t r = i2s_channel_read(s_rx, chunk, sizeof(chunk), &got, 50);
        if (r != ESP_OK && r != ESP_ERR_TIMEOUT) {
            ESP_LOGE(TAG, "i2s read failed: %s", esp_err_to_name(r));
            err = r;
            break;
        }
        // A timeout can still return a partial chunk (the driver copies whole
        // DMA buffers before it gives up), so keep whatever arrived.
        if (got == 0) {
            continue;
        }
        if (total + got > s_record_cap) {
            got = s_record_cap - total;
        }
        if (got > 0) {
            memcpy(s_record_buf + total, chunk, got);
            total += got;
        }
        if (total >= s_record_cap) {
            ESP_LOGI(TAG, "record buffer full");
            break;
        }
    }

    i2s_channel_disable(s_rx);
    i2s_channel_disable(s_tx);

    uint32_t elapsed_ms = static_cast<uint32_t>((esp_timer_get_time() - start_us) / 1000);
    ESP_LOGI(TAG, "recorded %u bytes in %u ms", static_cast<unsigned>(total),
             static_cast<unsigned>(elapsed_ms));
    *out_bytes = total;
    return err;
}

// ---------------------------------------------------------------------------
// WAV / multipart
// ---------------------------------------------------------------------------
void build_wav_header(uint8_t *hdr, uint32_t pcm_bytes)
{
    uint32_t riff_size = 36 + pcm_bytes;
    uint32_t fmt_size = 16;
    uint16_t audio_format = 1;  // PCM
    uint16_t channels = 1;
    uint32_t sample_rate = kSampleRate;
    uint32_t byte_rate = kBytesPerSecond;
    uint16_t block_align = kBytesPerSample;
    uint16_t bits = 16;

    memcpy(hdr + 0, "RIFF", 4);
    memcpy(hdr + 4, &riff_size, 4);
    memcpy(hdr + 8, "WAVE", 4);
    memcpy(hdr + 12, "fmt ", 4);
    memcpy(hdr + 16, &fmt_size, 4);
    memcpy(hdr + 20, &audio_format, 2);
    memcpy(hdr + 22, &channels, 2);
    memcpy(hdr + 24, &sample_rate, 4);
    memcpy(hdr + 28, &byte_rate, 4);
    memcpy(hdr + 32, &block_align, 2);
    memcpy(hdr + 34, &bits, 2);
    memcpy(hdr + 36, "data", 4);
    memcpy(hdr + 40, &pcm_bytes, 4);
}

esp_err_t http_write_all(esp_http_client_handle_t client, const void *data, size_t len)
{
    const uint8_t *p = static_cast<const uint8_t *>(data);
    while (len > 0) {
        int n = esp_http_client_write(client, reinterpret_cast<const char *>(p), static_cast<int>(len));
        if (n <= 0) {
            return ESP_FAIL;
        }
        p += n;
        len -= static_cast<size_t>(n);
    }
    return ESP_OK;
}

// ---------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------
esp_err_t parse_ask_response(const char *json, char *audio_url, size_t audio_url_size)
{
    audio_url[0] = '\0';

    cJSON *root = cJSON_Parse(json);
    if (!root) {
        ESP_LOGE(TAG, "JSON parse failed: %.160s", json);
        return ESP_ERR_INVALID_RESPONSE;
    }

    esp_err_t err = ESP_OK;
    const cJSON *ok = cJSON_GetObjectItemCaseSensitive(root, "ok");
    if (cJSON_IsBool(ok) && !cJSON_IsTrue(ok)) {
        const cJSON *jerr = cJSON_GetObjectItemCaseSensitive(root, "error");
        ESP_LOGE(TAG, "gateway error: %s", cJSON_IsString(jerr) ? jerr->valuestring : "(unknown)");
        err = ESP_FAIL;
    } else {
        const cJSON *jtext = cJSON_GetObjectItemCaseSensitive(root, "text");
        const cJSON *jreply = cJSON_GetObjectItemCaseSensitive(root, "reply");
        const cJSON *jaudio = cJSON_GetObjectItemCaseSensitive(root, "audio_url");
        if (cJSON_IsString(jtext)) {
            ESP_LOGI(TAG, "asr text: %s", jtext->valuestring);
        }
        if (cJSON_IsString(jreply)) {
            ESP_LOGI(TAG, "reply: %s", jreply->valuestring);
        }
        if (cJSON_IsString(jaudio) && jaudio->valuestring[0] != '\0') {
            if (strlen(jaudio->valuestring) >= audio_url_size) {
                ESP_LOGE(TAG, "audio_url too long");
                err = ESP_ERR_INVALID_SIZE;
            } else {
                strcpy(audio_url, jaudio->valuestring);
            }
        }
    }

    cJSON_Delete(root);
    return err;
}

// ---------------------------------------------------------------------------
// Gateway: multipart POST of the WAV, then parse the JSON reply.
// ---------------------------------------------------------------------------
esp_err_t ask_gateway(size_t pcm_bytes, char *audio_url, size_t audio_url_size)
{
    uint8_t wav_hdr[44];
    build_wav_header(wav_hdr, static_cast<uint32_t>(pcm_bytes));

    char part_hdr[256];
    int part_hdr_len = snprintf(part_hdr, sizeof(part_hdr),
                                "--%s\r\n"
                                "Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n"
                                "Content-Type: audio/wav\r\n"
                                "\r\n",
                                kBoundary);
    if (part_hdr_len <= 0 || part_hdr_len >= static_cast<int>(sizeof(part_hdr))) {
        return ESP_ERR_INVALID_SIZE;
    }

    char part_tail[64];
    int part_tail_len = snprintf(part_tail, sizeof(part_tail), "\r\n--%s--\r\n", kBoundary);
    if (part_tail_len <= 0 || part_tail_len >= static_cast<int>(sizeof(part_tail))) {
        return ESP_ERR_INVALID_SIZE;
    }

    size_t content_len = static_cast<size_t>(part_hdr_len) + sizeof(wav_hdr) + pcm_bytes +
                         static_cast<size_t>(part_tail_len);

    esp_http_client_config_t cfg = {};
    cfg.url = s_ask_url;
    cfg.method = HTTP_METHOD_POST;
    cfg.timeout_ms = 180000;  // ASR + chat + TTS can take a while
    cfg.buffer_size = 4096;

    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (!client) {
        ESP_LOGE(TAG, "esp_http_client_init failed");
        return ESP_ERR_NO_MEM;
    }

    char content_type[96];
    snprintf(content_type, sizeof(content_type), "multipart/form-data; boundary=%s", kBoundary);
    esp_http_client_set_header(client, "Content-Type", content_type);

    esp_err_t err = esp_http_client_open(client, static_cast<int>(content_len));
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "http open failed: %s", esp_err_to_name(err));
        esp_http_client_cleanup(client);
        return err;
    }

    err = http_write_all(client, part_hdr, static_cast<size_t>(part_hdr_len));
    if (err == ESP_OK) {
        err = http_write_all(client, wav_hdr, sizeof(wav_hdr));
    }
    size_t off = 0;
    while (err == ESP_OK && off < pcm_bytes) {
        size_t n = pcm_bytes - off;
        if (n > kUploadChunk) {
            n = kUploadChunk;
        }
        err = http_write_all(client, s_record_buf + off, n);
        off += n;
    }
    if (err == ESP_OK) {
        err = http_write_all(client, part_tail, static_cast<size_t>(part_tail_len));
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "upload failed: %s", esp_err_to_name(err));
        esp_http_client_cleanup(client);
        return err;
    }

    int64_t resp_len = esp_http_client_fetch_headers(client);
    int status = esp_http_client_get_status_code(client);
    if (status < 200 || status >= 300) {
        ESP_LOGE(TAG, "voice_ask HTTP %d", status);
        esp_http_client_cleanup(client);
        return ESP_FAIL;
    }
    if (resp_len >= static_cast<int64_t>(sizeof(s_http_resp))) {
        ESP_LOGW(TAG, "response %lld bytes, truncating to %u", static_cast<long long>(resp_len),
                 static_cast<unsigned>(sizeof(s_http_resp) - 1));
    }

    size_t total = 0;
    while (total < sizeof(s_http_resp) - 1) {
        int n = esp_http_client_read(client, s_http_resp + total,
                                     static_cast<int>(sizeof(s_http_resp) - 1 - total));
        if (n <= 0) {
            break;
        }
        total += static_cast<size_t>(n);
    }
    s_http_resp[total] = '\0';
    esp_http_client_cleanup(client);

    ESP_LOGI(TAG, "voice_ask HTTP %d, %u bytes of JSON", status, static_cast<unsigned>(total));
    if (total == 0) {
        return ESP_ERR_INVALID_RESPONSE;
    }
    return parse_ask_response(s_http_resp, audio_url, audio_url_size);
}

// ---------------------------------------------------------------------------
// Download the PCM reply into PSRAM.
// ---------------------------------------------------------------------------
esp_err_t download_audio(const char *url, uint8_t **out_buf, size_t *out_len)
{
    *out_buf = nullptr;
    *out_len = 0;

    esp_http_client_config_t cfg = {};
    cfg.url = url;
    cfg.method = HTTP_METHOD_GET;
    cfg.timeout_ms = 60000;
    cfg.buffer_size = 4096;

    esp_http_client_handle_t client = esp_http_client_init(&cfg);
    if (!client) {
        ESP_LOGE(TAG, "esp_http_client_init failed");
        return ESP_ERR_NO_MEM;
    }

    uint8_t *buf = nullptr;
    size_t total = 0;
    esp_err_t err = esp_http_client_open(client, 0);

    if (err == ESP_OK) {
        int64_t content_len = esp_http_client_fetch_headers(client);
        int status = esp_http_client_get_status_code(client);
        if (status < 200 || status >= 300) {
            ESP_LOGE(TAG, "audio download HTTP %d", status);
            err = ESP_FAIL;
        } else if (content_len > static_cast<int64_t>(kAudioMaxBytes)) {
            ESP_LOGE(TAG, "audio too large: %lld bytes", static_cast<long long>(content_len));
            err = ESP_ERR_INVALID_SIZE;
        } else {
            size_t cap = (content_len > 0) ? static_cast<size_t>(content_len) + 2 : 65536;
            if (cap < 4096) {
                cap = 4096;
            }
            buf = static_cast<uint8_t *>(heap_caps_malloc(cap, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
            if (!buf) {
                ESP_LOGE(TAG, "no PSRAM for audio buffer");
                err = ESP_ERR_NO_MEM;
            } else {
                for (;;) {
                    if (total == cap) {
                        if (cap >= kAudioMaxBytes) {
                            err = ESP_ERR_INVALID_SIZE;
                            break;
                        }
                        size_t new_cap = cap * 2;
                        if (new_cap > kAudioMaxBytes) {
                            new_cap = kAudioMaxBytes;
                        }
                        uint8_t *nb = static_cast<uint8_t *>(
                            heap_caps_realloc(buf, new_cap, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
                        if (!nb) {
                            err = ESP_ERR_NO_MEM;
                            break;
                        }
                        buf = nb;
                        cap = new_cap;
                    }
                    int n = esp_http_client_read(client, reinterpret_cast<char *>(buf + total),
                                                 static_cast<int>(cap - total));
                    if (n < 0) {
                        err = ESP_FAIL;
                        break;
                    }
                    if (n == 0) {
                        break;  // EOF
                    }
                    total += static_cast<size_t>(n);
                }
                if (err == ESP_OK && total == 0) {
                    err = ESP_ERR_INVALID_RESPONSE;
                }
                if (err != ESP_OK) {
                    heap_caps_free(buf);
                    buf = nullptr;
                }
            }
        }
    } else {
        ESP_LOGE(TAG, "audio download open failed: %s", esp_err_to_name(err));
    }

    esp_http_client_cleanup(client);

    if (err == ESP_OK) {
        ESP_LOGI(TAG, "downloaded %u bytes of PCM", static_cast<unsigned>(total));
        *out_buf = buf;
        *out_len = total;
    }
    return err;
}

// ---------------------------------------------------------------------------
// Playback
// ---------------------------------------------------------------------------
esp_err_t tx_write_mono_as_stereo(const int16_t *src, size_t mono_samples);

esp_err_t play_pcm(const uint8_t *data, size_t len)
{
    if (!data || len < 2) {
        return ESP_ERR_INVALID_SIZE;
    }
    if (len & 1u) {
        ESP_LOGW(TAG, "odd PCM length %u, dropping the last byte", static_cast<unsigned>(len));
        len &= ~static_cast<size_t>(1);
    }

    esp_err_t err = i2s_channel_enable(s_tx);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "enable tx failed: %s", esp_err_to_name(err));
        return err;
    }

    size_t off = 0;
    while (off < len && err == ESP_OK) {
        size_t chunk = len - off;
        if (chunk > 512) chunk = 512;
        chunk &= ~static_cast<size_t>(1);
        if (chunk == 0) break;
        err = tx_write_mono_as_stereo(reinterpret_cast<const int16_t *>(data + off), chunk / 2);
        off += chunk;
    }

    if (err == ESP_OK) {
        // Let the DMA ring drain before stopping the clock (no cut tail / click).
        static const uint8_t silence[1024] = {0};
        size_t written = 0;
        i2s_channel_write(s_tx, silence, sizeof(silence), &written, 1000);
        vTaskDelay(pdMS_TO_TICKS(200));
    }

    i2s_channel_disable(s_tx);
    ESP_LOGI(TAG, "played %u bytes", static_cast<unsigned>(off));
    return err;
}


// 把单声道 16-bit PCM 扩成 TX 需要的 LRLR 立体声帧再写。
esp_err_t tx_write_mono_as_stereo(const int16_t *src, size_t mono_samples)
{
    size_t off = 0;
    int16_t out[512];
    while (off < mono_samples) {
        size_t n = mono_samples - off;
        if (n > 256) n = 256;
        for (size_t i = 0; i < n; i++) {
            out[i * 2] = src[off + i];
            out[i * 2 + 1] = src[off + i];
        }
        size_t written = 0;
        esp_err_t err = i2s_channel_write(s_tx, out, n * 2 * sizeof(int16_t), &written, 1000);
        if (err != ESP_OK) return err;
        off += n;
    }
    return ESP_OK;
}

esp_err_t play_beep()
{
    // 1 kHz at 16 kHz = exactly 16 samples per period, so the table loops
    // without any phase drift. 480 samples = 30 ms per chunk.
    static const int16_t sine16[16] = {
        0, 2296, 4243, 5543, 6000, 5543, 4243, 2296,
        0, -2296, -4243, -5543, -6000, -5543, -4243, -2296,
    };
    int16_t buf[480];
    for (int i = 0; i < 480; i++) {
        buf[i] = sine16[i & 15];
    }
    static const uint8_t gap[1280 * 2] = {0};  // 80 ms of silence

    esp_err_t err = i2s_channel_enable(s_tx);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "beep: enable tx failed: %s", esp_err_to_name(err));
        return err;
    }

    for (int beep = 0; beep < 3 && err == ESP_OK; beep++) {
        for (int k = 0; k < 4 && err == ESP_OK; k++) {  // 4 x 30 ms = 120 ms
            size_t written = 0;
            err = i2s_channel_write(s_tx, buf, sizeof(buf), &written, 1000);
        }
        if (beep < 2 && err == ESP_OK) {
            size_t written = 0;
            err = i2s_channel_write(s_tx, gap, sizeof(gap), &written, 1000);
        }
    }

    if (err == ESP_OK) {
        static const uint8_t silence[1024] = {0};
        size_t written = 0;
        i2s_channel_write(s_tx, silence, sizeof(silence), &written, 1000);
        vTaskDelay(pdMS_TO_TICKS(200));
    }

    i2s_channel_disable(s_tx);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "beep failed: %s", esp_err_to_name(err));
    }
    return err;
}

// ---------------------------------------------------------------------------
// Worker task
// ---------------------------------------------------------------------------
esp_err_t build_audio_url(const char *audio_url, char *out, size_t out_size)
{
    if (strncmp(audio_url, "http://", 7) == 0 || strncmp(audio_url, "https://", 8) == 0) {
        if (strlen(audio_url) >= out_size) {
            return ESP_ERR_INVALID_SIZE;
        }
        strcpy(out, audio_url);
        return ESP_OK;
    }
    const char *sep = (audio_url[0] == '/') ? "" : "/";
    int n = snprintf(out, out_size, "%s%s%s", s_gateway, sep, audio_url);
    if (n < 0 || n >= static_cast<int>(out_size)) {
        return ESP_ERR_INVALID_SIZE;
    }
    return ESP_OK;
}

void handle_touch()
{
    size_t pcm_bytes = 0;
    esp_err_t err = record_audio(&pcm_bytes);
    if (err != ESP_OK) {
        fail(err, "record");
        return;
    }
    if (pcm_bytes < kMinRecordBytes) {
        ESP_LOGW(TAG, "recording too short (%u bytes), ignored", static_cast<unsigned>(pcm_bytes));
        set_state(kIdle);
        return;
    }

#if VOICE_LOCAL_LOOPBACK
    // 本地回放模式：录音结束后直接把刚才说的话从喇叭放出来（不经过网关）。
    set_state(kSpeaking);
    {
        size_t off = 0;
        esp_err_t perr = i2s_channel_enable(s_tx);
        while (perr == ESP_OK && off + 2 <= pcm_bytes) {
            size_t chunk = pcm_bytes - off;
            if (chunk > 1024) chunk = 1024;
            chunk &= ~static_cast<size_t>(1);
            perr = tx_write_mono_as_stereo(reinterpret_cast<const int16_t *>(s_record_buf + off), chunk / 2);
            off += chunk;
        }
        int16_t silence[256] = {0};
        if (perr == ESP_OK) tx_write_mono_as_stereo(silence, 256);
        vTaskDelay(pdMS_TO_TICKS(80));
        i2s_channel_disable(s_tx);
    }
    ESP_LOGI(TAG, "loopback replayed %u bytes", (unsigned)pcm_bytes);
    set_state(kIdle);
    return;
#endif

    set_state(kThinking);

    char audio_url[kAudioUrlMax] = {};
    err = ask_gateway(pcm_bytes, audio_url, sizeof(audio_url));
    if (err != ESP_OK) {
        fail(err, "voice_ask");
        return;
    }
    if (audio_url[0] == '\0') {
        ESP_LOGW(TAG, "gateway returned no audio_url");
        set_state(kIdle);
        return;
    }

    char full_url[768] = {};
    err = build_audio_url(audio_url, full_url, sizeof(full_url));
    if (err != ESP_OK) {
        fail(err, "audio_url");
        return;
    }

    uint8_t *pcm = nullptr;
    size_t pcm_len = 0;
    err = download_audio(full_url, &pcm, &pcm_len);
    if (err != ESP_OK) {
        fail(err, "audio download");
        return;
    }

    set_state(kSpeaking);
    err = play_pcm(pcm, pcm_len);
    heap_caps_free(pcm);
    if (err != ESP_OK) {
        fail(err, "playback");
        return;
    }
    set_state(kIdle);
}

void handle_beep()
{
    esp_err_t err = play_beep();
    if (err != ESP_OK) {
        fail(err, "beep");
        return;
    }
    set_state(kIdle);
}


void handle_record_only()
{
    size_t bytes = 0;
    esp_err_t err = record_audio(&bytes);
    if (err != ESP_OK) {
        fail(err, "record");
        return;
    }
    // 统计：判断麦克风是否真的拾到了声音（全 0 / 全相同 = 没信号）
    const int16_t *s16 = reinterpret_cast<const int16_t *>(s_record_buf);
    size_t n = bytes / 2;
    int32_t min = 32767, max = -32768;
    int64_t sum_abs = 0;
    for (size_t i = 0; i < n; i++) {
        int32_t v = s16[i];
        if (v < min) min = v;
        if (v > max) max = v;
        sum_abs += (v < 0 ? -v : v);
    }
    int32_t mean = n ? static_cast<int32_t>(sum_abs / static_cast<int64_t>(n)) : 0;
    ESP_LOGI(TAG, "MIC TEST: %u bytes, min=%ld max=%ld mean|x|=%ld%s",
             static_cast<unsigned>(bytes), (long)min, (long)max, (long)mean,
             (max - min <= 1) ? "  <-- flat/constant, mic not outputting signal" : "");
    // 把前 2 秒波形粗略打成 1 秒一行的 RMS，方便判断
    for (size_t sec = 0; sec * kSampleRate * 2 < bytes && sec < 3; sec++) {
        size_t start = sec * kSampleRate;
        size_t end = start + kSampleRate;
        if (end > n) end = n;
        int64_t acc = 0;
        for (size_t i = start; i < end; i++) {
            int32_t v = s16[i];
            acc += (v * v);
        }
        ESP_LOGI(TAG, "MIC TEST sec%u rms=%ld", static_cast<unsigned>(sec),
                 (long)(end > start ? sqrt((double)acc / (end - start)) : 0));
    }
    set_state(kIdle);
}

void voice_task(void *arg)
{
    (void)arg;
    VoiceEvent evt;
    for (;;) {
        if (xQueueReceive(s_evt_queue, &evt, portMAX_DELAY) != pdTRUE) {
            continue;
        }
        if (evt == kEventTouch) {
            handle_touch();
        } else if (evt == kEventRecordOnly) {
            handle_record_only();
        } else {
            handle_beep();
        }
    }
}

}  // namespace

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------
esp_err_t voice_assistant_init(const char *gateway_base_url)
{
    if (s_inited.load(std::memory_order_acquire)) {
        ESP_LOGW(TAG, "already initialized, ignoring");
        return ESP_OK;
    }
    if (!gateway_base_url || gateway_base_url[0] == '\0') {
        ESP_LOGE(TAG, "empty gateway url");
        return ESP_ERR_INVALID_ARG;
    }
    if (strncmp(gateway_base_url, "http://", 7) != 0 &&
        strncmp(gateway_base_url, "https://", 8) != 0) {
        ESP_LOGE(TAG, "gateway url must start with http:// or https://");
        return ESP_ERR_INVALID_ARG;
    }
    size_t len = strlen(gateway_base_url);
    if (len >= sizeof(s_gateway)) {
        ESP_LOGE(TAG, "gateway url too long");
        return ESP_ERR_INVALID_ARG;
    }
    memcpy(s_gateway, gateway_base_url, len + 1);
    while (len > 0 && s_gateway[len - 1] == '/') {
        s_gateway[--len] = '\0';
    }
    int n = snprintf(s_ask_url, sizeof(s_ask_url), "%s%s", s_gateway, kAskPath);
    if (n < 0 || n >= static_cast<int>(sizeof(s_ask_url))) {
        ESP_LOGE(TAG, "ask url too long");
        return ESP_ERR_INVALID_SIZE;
    }

    // Record buffer lives in PSRAM (480 KB). If PSRAM is unavailable, fall back
    // to 3 s in internal RAM and say so loudly.
    s_record_buf = static_cast<uint8_t *>(heap_caps_malloc(kRecordBytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if (s_record_buf) {
        s_record_cap = kRecordBytes;
        s_record_max_ms = static_cast<uint32_t>(kMaxRecordSeconds) * 1000;
        ESP_LOGI(TAG, "record buffer: %u bytes in PSRAM (%d s)",
                 static_cast<unsigned>(s_record_cap), kMaxRecordSeconds);
    } else {
        ESP_LOGW(TAG, "PSRAM alloc failed, falling back to %d s in internal RAM", kFallbackRecordSeconds);
        s_record_buf = static_cast<uint8_t *>(
            heap_caps_malloc(kFallbackRecordBytes, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT));
        if (!s_record_buf) {
            ESP_LOGE(TAG, "no memory for record buffer");
            return ESP_ERR_NO_MEM;
        }
        s_record_cap = kFallbackRecordBytes;
        s_record_max_ms = static_cast<uint32_t>(kFallbackRecordSeconds) * 1000;
    }

    esp_err_t err = i2s_init();
    if (err != ESP_OK) {
        heap_caps_free(s_record_buf);
        s_record_buf = nullptr;
        s_record_cap = 0;
        return err;
    }

    s_evt_queue = xQueueCreate(4, sizeof(VoiceEvent));
    if (!s_evt_queue) {
        ESP_LOGE(TAG, "xQueueCreate failed");
        i2s_del_channel(s_tx);
        i2s_del_channel(s_rx);
        s_tx = nullptr;
        s_rx = nullptr;
        heap_caps_free(s_record_buf);
        s_record_buf = nullptr;
        return ESP_ERR_NO_MEM;
    }

    if (xTaskCreate(voice_task, "voice_assist", 10240, nullptr, 5, &s_task) != pdPASS) {
        ESP_LOGE(TAG, "xTaskCreate failed");
        vQueueDelete(s_evt_queue);
        s_evt_queue = nullptr;
        i2s_del_channel(s_tx);
        i2s_del_channel(s_rx);
        s_tx = nullptr;
        s_rx = nullptr;
        heap_caps_free(s_record_buf);
        s_record_buf = nullptr;
        return ESP_ERR_NO_MEM;
    }

    s_state.store(kIdle, std::memory_order_release);
    s_inited.store(true, std::memory_order_release);
    ESP_LOGI(TAG, "ready, gateway=%s", s_gateway);
    return ESP_OK;
}

void voice_assistant_on_touch()
{
    if (!s_inited.load(std::memory_order_acquire)) {
        ESP_LOGW(TAG, "not initialized");
        return;
    }

    int st = s_state.load(std::memory_order_acquire);
    if (st == kIdle) {
        // Clear the stop flag before publishing LISTENING so a very quick
        // second touch is never lost.
        s_stop_requested.store(false, std::memory_order_release);
        int expected = kIdle;
        if (!s_state.compare_exchange_strong(expected, kListening)) {
            return;
        }
        VoiceEvent evt = kEventTouch;
        if (xQueueSend(s_evt_queue, &evt, 0) != pdTRUE) {
            ESP_LOGW(TAG, "event queue full, touch dropped");
            s_state.store(kIdle, std::memory_order_release);
            return;
        }
        ESP_LOGI(TAG, "touch: start listening");
        return;
    }
    if (st == kListening) {
        s_stop_requested.store(true, std::memory_order_release);
        ESP_LOGI(TAG, "touch: stop listening");
        return;
    }
    ESP_LOGI(TAG, "touch ignored in state %s", state_name(st));
}

const char *voice_assistant_state()
{
    return state_name(s_state.load(std::memory_order_acquire));
}

bool voice_assistant_is_busy()
{
    int st = s_state.load(std::memory_order_acquire);
    return st == kListening || st == kThinking || st == kSpeaking;
}

void voice_assistant_play_alert_beep()
{
    if (!s_inited.load(std::memory_order_acquire)) {
        return;
    }
    int expected = kIdle;
    if (!s_state.compare_exchange_strong(expected, kSpeaking)) {
        return;  // busy: drop the beep instead of queueing it
    }
    VoiceEvent evt = kEventBeep;
    if (xQueueSend(s_evt_queue, &evt, 0) != pdTRUE) {
        s_state.store(kIdle, std::memory_order_release);
    }
}

void voice_assistant_play_tone(int freq_hz, int duration_ms)
{
    if (!s_inited.load(std::memory_order_acquire)) return;
    int expected = kIdle;
    if (!s_state.compare_exchange_strong(expected, kSpeaking)) return;
    if (freq_hz <= 0) freq_hz = 1000;
    if (duration_ms <= 0) duration_ms = 500;
    const int period = kSampleRate / freq_hz;  // 每周期采样数
    int16_t buf[512];
    size_t written = 0;
    esp_err_t err = i2s_channel_enable(s_tx);
    if (err != ESP_OK) {
        s_state.store(kIdle, std::memory_order_release);
        ESP_LOGE(TAG, "tone: enable tx failed: %s", esp_err_to_name(err));
        return;
    }
    int total = (kSampleRate * duration_ms) / 1000;
    int done = 0;
    while (done < total && err == ESP_OK) {
        int n = 0;
        for (; n < 512 && done + n < total; n++) {
            buf[n] = (((done + n) / (period > 0 ? period : 1)) & 1) ? 6000 : -6000;
        }
        err = tx_write_mono_as_stereo(buf, n);
        done += n;
    }
    int16_t silence[256] = {0};
    tx_write_mono_as_stereo(silence, 256);
    vTaskDelay(pdMS_TO_TICKS(80));
    i2s_channel_disable(s_tx);
    s_state.store(kIdle, std::memory_order_release);
}

void voice_assistant_loopback_test(int duration_ms)
{
    if (!s_inited.load(std::memory_order_acquire)) return;
    if (duration_ms <= 0) duration_ms = 3000;
    size_t bytes = static_cast<size_t>(kSampleRate) * 2 * (duration_ms / 1000);
    if (bytes > s_record_cap) bytes = s_record_cap;
    int expected = kIdle;
    if (!s_state.compare_exchange_strong(expected, kListening)) return;
    size_t got = 0, written = 0;
    esp_err_t err = i2s_channel_enable(s_tx);
    if (err == ESP_OK) {
        err = i2s_channel_enable(s_rx);
        if (err == ESP_OK) {
            const int64_t end = esp_timer_get_time() + (int64_t)duration_ms * 1000;
            while (got < bytes && esp_timer_get_time() < end) {
                size_t want = bytes - got;
                if (want > 1024) want = 1024;
                size_t n = 0;
                if (i2s_channel_read(s_rx, s_record_buf + got, want, &n, 500) != ESP_OK) break;
                got += n;
            }
            i2s_channel_disable(s_rx);
        }
    }
    if (got > 0) {
        ESP_LOGI(TAG, "loopback: recorded %u bytes, playing back", (unsigned)got);
        size_t off = 0;
        while (off + 2 <= got) {
            size_t chunk = got - off;
            if (chunk > 1024) chunk = 1024;
            chunk &= ~static_cast<size_t>(1);
            if (tx_write_mono_as_stereo(reinterpret_cast<const int16_t *>(s_record_buf + off), chunk / 2) != ESP_OK) break;
            off += chunk;
        }
    } else {
        ESP_LOGE(TAG, "loopback: recorded 0 bytes (mic not wired?)");
    }
    i2s_channel_disable(s_tx);
    s_state.store(kIdle, std::memory_order_release);
}

void voice_assistant_record_start(int max_ms)
{
    if (!s_inited.load(std::memory_order_acquire)) return;
    if (max_ms <= 0 || max_ms > 15000) max_ms = 5000;
    s_stop_requested.store(false, std::memory_order_release);
    s_record_max_ms = static_cast<uint32_t>(max_ms);
    int expected = kIdle;
    if (!s_state.compare_exchange_strong(expected, kListening)) return;
    VoiceEvent evt = kEventRecordOnly;
    if (xQueueSend(s_evt_queue, &evt, 0) != pdTRUE) {
        s_state.store(kIdle, std::memory_order_release);
        return;
    }
    ESP_LOGI(TAG, "MIC TEST: recording up to %d ms - speak now", max_ms);
}

void voice_assistant_record_stop()
{
    s_stop_requested.store(true, std::memory_order_release);
}
