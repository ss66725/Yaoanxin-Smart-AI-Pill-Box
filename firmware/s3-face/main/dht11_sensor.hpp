/*
 * DHT11 单总线温湿度（GPIO1，接线见 medbox_hw_config.h）
 * ---------------------------------------------------------------------------
 * 设计要点：
 *   - 用 esp_rom_delay_us / esp_timer_get_time 做微秒级时序，不依赖任何 RTOS 定时精度；
 *   - 每一个等待都有上限，超时/校验失败只返回 false，不阻塞、不 abort、不 assert；
 *   - 上电后 MEDBOX_DHT11_POWERON_DELAY_MS 内拒绝读数（DHT11 需要 ~1s 稳定）；
 *   - 采样周期由调用方控制（建议 2s，见 MEDBOX_DHT11_SAMPLE_PERIOD_MS）。
 *
 * 线程/调用约束：非线程安全（只有一条总线）。请在同一个任务里调用
 * dht11_read()；不要在中断里调用。
 */
#pragma once

#include <stdint.h>
#include <stdbool.h>

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/* 配置 GPIO1（开漏 + 可选内部上拉）。可重复调用；dht11_read() 会在没初始化时自动调它。 */
esp_err_t dht11_init(void);

/*
 * 读一次真实数据。成功返回 true 并写 *temp_c / *humidity_pct（任一指针可为 NULL）。
 * 失败（超时 / 时序错 / 校验错 / 上电未稳定）返回 false，不修改输出参数。
 *
 * 若距上次真实读不足 MEDBOX_DHT11_MIN_INTERVAL_MS，则直接返回上一次成功的结果
 * （缓存语义，不访问总线）；此时若还没有成功过，返回 false。
 *
 * 阻塞时间：约 MEDBOX_DHT11_START_LOW_MS + 5ms（正常 < 30ms）。
 */
bool dht11_read(float *temp_c, float *humidity_pct);

/* 取上一次成功读到的值，不访问总线。从未成功过返回 false。 */
bool dht11_read_cached(float *temp_c, float *humidity_pct);

/* 是否已经读到过一次有效数据 */
bool dht11_has_valid(void);

/* 诊断计数：成功次数 / 失败次数（掉电清零） */
uint32_t dht11_ok_count(void);
uint32_t dht11_fail_count(void);

#ifdef __cplusplus
}
#endif
