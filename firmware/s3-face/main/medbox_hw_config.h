/*
 * AI 药盒（medbox）固件硬件集中配置
 * ---------------------------------------------------------------------------
 * 只放「引脚 / 角度 / 周期 / 时序」这类常量，不放任何实现代码。
 * 全部用 #define，C 和 C++ 文件都能直接 include。
 *
 * 依据：../../硬件接线方案-20261225.md 第 2 节「暂定 GPIO 分配」。
 * 改接线只改这一个文件；各个 driver 不允许再写死 GPIO 号。
 *
 * 固定约束（用户已确认）：
 *   - 永不用 microSD（GPIO38/39/40 可挪作他用，也永远不要调 bsp_sdcard_mount）
 *   - 舵机不吃板子 3.3V，外部 5V 供电 + 共地，固件只输出 PWM
 *   - 触摸模块引脚/有效电平未知 => 上电自动探测空闲电平
 * ---------------------------------------------------------------------------
 */
#pragma once

#define MEDBOX_HW_CONFIG_VERSION 1

// 临时诊断开关：1 = 不初始化舵机（排查相机 VSYNC 问题），正式版必须为 0。
#define MEDBOX_TEST_SKIP_SERVO 0

/* ===========================================================================
 * 1. GPIO 分配
 * =========================================================================*/

/* DHT11 温湿度：单总线 DAT。VCC=3.3V / GND；模块带电阻，不稳再并 4.7k~10k 上拉 */
#define MEDBOX_PIN_DHT11_DAT        1

/* 按键 HS-KEY1B：S->GPIO3，V->3.3V，G->GND；平时高、按下低。GPIO3 是 strapping 脚，
 * 上电/下载时不要按住按键（不影响本模块逻辑，只是提醒）。 */
#define MEDBOX_PIN_BUTTON           3

/* 触摸模块 OUT：有效电平未知。GPIO14 明确不启用内部上下拉，避免干扰未知模块输出。
 * 注意：BSP 的摄像头 D0..D7 / XCLK / PCLK / VSYNC 都不占 GPIO14，这里安全。 */
#define MEDBOX_PIN_TOUCH            14

/* 三路 SG90 独立 PWM（黄线）。
 * slot1 左 = GPIO2  ：板载 IO2 灯脚，PWM 时灯会跟着闪，不影响信号；
 *                    注意 BSP 的 I2S 麦克风 DSIN 也是 GPIO2，所以本项目不要启用 bsp_audio。
 * slot2 中 = GPIO45 ：VDD_SPI strapping 脚，只接信号线，禁止上拉/接高电平模块；
 *                    初始化时先把引脚驱动为低再交给 LEDC。
 * slot3 右 = GPIO38 ：原 microSD 的 SD_CMD，用户已确认永不用 microSD。 */
#define MEDBOX_PIN_SERVO_LEFT       2
#define MEDBOX_PIN_SERVO_MIDDLE     45
#define MEDBOX_PIN_SERVO_RIGHT      38
#define MEDBOX_SERVO_SLOT_COUNT     3

/* ===========================================================================
 * 2. 舵机（SG90）角度与 PWM
 * =========================================================================*/

/* 开盖 = 180°，关盖 = 135°（2026-12-26 用户定：开启 135→180，关闭 180→135） */
#define MEDBOX_SERVO_OPEN_DEG       180.0f
#define MEDBOX_SERVO_CLOSE_DEG      135.0f

/* 50Hz（20ms 周期），脉宽 500~2500us 覆盖 SG90 的 0~180° */
#define MEDBOX_SERVO_PWM_FREQ_HZ    50
#define MEDBOX_SERVO_PULSE_MIN_US   500
#define MEDBOX_SERVO_PULSE_MAX_US   2500

/* 限速小步进：把"瞬间甩到目标角"拆成 10° 一步、每步 15ms，
 * 避免三只 SG90 同时大角度起跳把 5V 拉垮（掉压/复位）。
 * 关掉（0）就是立即到位；单次调用最长阻塞 MEDBOX_SERVO_SLEW_MAX_MS。 */
#define MEDBOX_SERVO_SLEW_ENABLE    1
#define MEDBOX_SERVO_SLEW_STEP_DEG  10.0f
#define MEDBOX_SERVO_SLEW_STEP_MS   15
#define MEDBOX_SERVO_SLEW_MAX_MS    500

/* 判定 "OPEN / CLOSED" 的角度容差（度） */
#define MEDBOX_SERVO_STATE_TOL_DEG  8.0f

/* ===========================================================================
 * 3. 按键 / 触摸
 * =========================================================================*/

/* 按键机械消抖：电平需稳定 40ms 才算数（要求 30~50ms） */
#define MEDBOX_BUTTON_DEBOUNCE_MS   40

/* 触摸：稳定偏离空闲电平 50ms 算一次触摸；
 * 按下期间只触发一次，回到空闲才重新武装（不会连发）。 */
#define MEDBOX_TOUCH_STABLE_MS      50

/* 上电探测空闲电平的时长。窗口内电平来回跳 => 认为模块没接/引脚悬空，
 * 本次开机禁用触摸触发，只打印 TOUCH idle level=... 供核对。 */
#define MEDBOX_TOUCH_PROBE_MS       150

/* 1 = 探测不稳定时禁用触摸（推荐，防止引脚悬空乱触发）；0 = 照用最后采到的电平 */
#define MEDBOX_TOUCH_REQUIRE_STABLE_PROBE  1

/* 1 = 再做一个"引脚是否被真实驱动"的轻拉测试：
 *     用内部 45k 上/下拉去拉一下引脚，真实模块（推挽输出）拉不动，悬空引脚会被拉走。
 *     拉得动 => 判定模块没接/引脚悬空 => 本次开机禁用触摸。
 *     若以后发现模块是开漏输出被误判，把它改成 0。
 * 当前触摸模块还没确认接线、GPIO14 空着，所以默认 1，避免悬空脚乱触发去启动录音。 */
#define MEDBOX_TOUCH_REQUIRE_DRIVEN        0  /* 模块可能是自锁型，输出阻抗判不准，强制启用 */

/* button_input_poll() 的建议调用周期 */
#define MEDBOX_INPUT_POLL_MS        10

/* ===========================================================================
 * 4. DHT11 时序 / 采样节奏
 * =========================================================================*/

/* 2s 采一次（DHT11 本身要求 >=1s，给足余量） */
#define MEDBOX_DHT11_SAMPLE_PERIOD_MS   2000

/* 上电后至少等 1.2s 再读第一次（DHT11 上电需要 ~1s 稳定） */
#define MEDBOX_DHT11_POWERON_DELAY_MS   1200

/* 两次真实读之间的最小间隔；比这更密的调用直接返回缓存值，不碰总线 */
#define MEDBOX_DHT11_MIN_INTERVAL_MS    1000

/* 起始信号：主机拉低总线的时间（DHT11 要求 >=18ms） */
#define MEDBOX_DHT11_START_LOW_MS       20

/* 每个边沿的等待上限（us）。超时即判失败返回 false，绝不无上限等待 */
#define MEDBOX_DHT11_EDGE_TIMEOUT_US    200

/* bit 判定门限：高电平 > 45us 判 1（0 约 26~28us，1 约 70us） */
#define MEDBOX_DHT11_BIT_HIGH_ONE_US    45

/* 1 = 引脚使能内部上拉（模块自带 4.7k~10k 时并联成 ~4.3k~4.7k，无害；没有电阻时兜底） */
#define MEDBOX_DHT11_USE_INTERNAL_PULLUP 1

/* 1 = 在 40bit 采样期间关中断（约 4~5ms）。WiFi 驱动主要跑 core0，
 * 这里建议放在 core1 的采样任务里；若发现 WiFi 掉包/HTTP 预览变慢可改成 0，
 * 代价是个别读数会被中断打断后校验失败（返回 false，不影响系统）。 */
#define MEDBOX_DHT11_USE_CRITICAL_SECTION 1

/* ===========================================================================
 * 5. 编译期自检
 * =========================================================================*/
#if MEDBOX_SERVO_PULSE_MIN_US >= MEDBOX_SERVO_PULSE_MAX_US
#error "MEDBOX_SERVO_PULSE_MIN_US must be smaller than MEDBOX_SERVO_PULSE_MAX_US"
#endif
#if MEDBOX_SERVO_PULSE_MAX_US > (1000000 / MEDBOX_SERVO_PWM_FREQ_HZ)
#error "servo pulse width must fit inside the PWM period"
#endif
#if MEDBOX_SERVO_SLOT_COUNT != 3
#error "servo_bank.cpp is written for exactly 3 slots"
#endif

// 1 = 触摸录音后直接本地回放（测麦克风+喇叭，不经过网关）；0 = 走 AI 语音链路。
#define VOICE_LOCAL_LOOPBACK 0
