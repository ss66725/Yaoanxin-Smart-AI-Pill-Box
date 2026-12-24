# Third-party notices

本项目原创代码和文档以根目录 [LICENSE](LICENSE)（MIT）发布。以下第三方组件/依赖仍遵循各自许可证：

| 组件 | 位置 / 依赖 | 许可证 / 说明 |
|---|---|---|
| `esp32_s3_eye` BSP（修改版，XCLK 20MHz 等） | `firmware/s3-face/components/esp32_s3_eye/` | Apache License 2.0，见该目录 `LICENSE`；源自 Espressif ESP BSP 组件 |
| ESP-IDF、ESP-WHO、`espressif/esp32-camera` | 外部 SDK/组件管理器依赖，未整体打包 | 各自许可证；使用 ESP-WHO 需自行获取并遵守其许可证 |
| Flutter / Dart 包（`http`, `image_picker`, `shared_preferences`, `audioplayers`, `flutter_lints` 等） | `app/pubspec.yaml` / `pubspec.lock` | 各自许可证（BSD/Apache/MIT 等），以 `pubspec.lock` 与包仓库为准 |
| FastAPI / Uvicorn / httpx / python-multipart / pytest | `gateway/requirements.txt` | 各自许可证（MIT/BSD/Apache 等） |
| TokenHub / Tencent Cloud 模型 API | 运行时外部服务 | 由用户自行申请账号与密钥，受其服务条款约束；本仓库不包含密钥或配额 |
| Arduino 生态与 ESP32 核心 | 构建依赖，未打包 | LGPL/其他适用许可证，以 Arduino-ESP32 发行版为准 |
| 3D CAD / EDA 设计文件 | `hardware/cad`, `hardware/pcb` | 团队原创设计文件；SolidWorks / 嘉立创 EDA 等工具自身许可证由使用者遵守 |

**不包含的第三方内容**：ESP-WHO 源码、ESP-IDF、人脸检测/识别模型权重（`face.db`）、TokenHub key、真实药品/人脸图片、竞赛参考资料中非本团队的渲染图。
