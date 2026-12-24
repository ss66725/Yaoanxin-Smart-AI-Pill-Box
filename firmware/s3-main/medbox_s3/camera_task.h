#pragma once
#include <Arduino.h>

// 摄像头任务对外接口（实现见 camera_task.cpp）
// 摄像头在独立的 FreeRTOS 任务里初始化和拍照上传，避免阻塞开盖/按键/轮询。

// 启动摄像头任务（非阻塞；可重复调用）。ENABLE_CAMERA=0 时返回 false。
bool cameraTaskStart();

// 请求拍一张并 POST 到网关 /api/vision（非阻塞；摄像头未就绪时返回 false）。
bool cameraRequestCapture();

// 摄像头是否已初始化成功。
bool cameraIsReady();

// 统计：上传成功 / 失败次数（含拍照失败）。
uint32_t cameraUploadOkCount();
uint32_t cameraUploadFailCount();
