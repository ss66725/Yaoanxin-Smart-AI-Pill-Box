set(src_dirs        ./)
set(include_dirs    ./)

set(requires who_spiflash_fatfs
             who_recognition_app
             who_recognition
             who_frame_lcd_disp
             who_frame_cap
             who_lcd
             who_task
             esp_video_cxx
             esp_wifi
             esp_netif
             esp_event
             nvs_flash
             esp_http_client
             esp_http_server
             esp_timer
             json
             esp_driver_i2s
             esp_driver_ledc
             esp_driver_gpio
             esp_driver_i2c
             esp_psram
             lvgl
             esp_lvgl_port
             esp_lcd
             esp32_s3_eye)

idf_component_register(SRC_DIRS ${src_dirs} INCLUDE_DIRS ${include_dirs} REQUIRES ${requires})
