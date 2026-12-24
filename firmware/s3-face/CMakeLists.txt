# AI Medbox face check-in (ESP32-S3-CAM N16R8 + OV3660 + optional ST7789 240x240)
# Set ESP_WHO_DIR to a local Espressif ESP-WHO checkout before building.
cmake_minimum_required(VERSION 3.5)

if (NOT DEFINED ENV{ESP_WHO_DIR} OR "$ENV{ESP_WHO_DIR}" STREQUAL "")
    message(FATAL_ERROR "ESP_WHO_DIR is required: set it to your ESP-WHO checkout directory, e.g. $env:ESP_WHO_DIR='C:/Espressif/esp-who'")
else()
    set(ESP_WHO_DIR "$ENV{ESP_WHO_DIR}")
endif()
message(STATUS "ESP-WHO: ${ESP_WHO_DIR}")

set(EXTRA_COMPONENT_DIRS ${ESP_WHO_DIR}/components/who_task
                         ${ESP_WHO_DIR}/components/who_peripherals/esp_video_cxx
                         ${ESP_WHO_DIR}/components/who_peripherals/who_lcd
                         ${ESP_WHO_DIR}/components/who_peripherals/who_spiflash_fatfs
                         ${ESP_WHO_DIR}/components/who_frame_cap
                         ${ESP_WHO_DIR}/components/who_frame_lcd_disp
                         ${ESP_WHO_DIR}/components/who_detect
                         ${ESP_WHO_DIR}/components/who_recognition
                         ${ESP_WHO_DIR}/components/who_app/who_recognition_app)

# This project is not one of ESP-WHO's example directory names, so set BSP explicitly.
set(BSP "esp32_s3_eye" CACHE STRING "Board support package")
add_compile_options(-fdiagnostics-color=always)
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(s3_face)
