# -*- coding: utf-8 -*-
"""生成「单色屏板」药盒接线总图（1.3" OLED 12864 I2C）。输出 接线图/硬件接线总图-单色屏板-20261225.png"""
from PIL import Image, ImageDraw, ImageFont

W, H = 2400, 1720
BG = "white"
INK = (20, 20, 20)
MUTED = (110, 118, 128)
BOARD = (26, 26, 26)
ORANGE = (230, 126, 34)   # 3.3V
RED = (192, 57, 43)       # 5V
GND = (44, 62, 80)        # GND
I2C = (41, 128, 185)      # I2C（OLED）
PURPLE = (142, 68, 173)   # I2S
TEAL = (22, 160, 133)     # 单线
GOLD = (196, 154, 12)     # PWM

F = "C:/Windows/Fonts/msyh.ttc"
FB = "C:/Windows/Fonts/msyhbd.ttc"


def font(size, bold=False):
    return ImageFont.truetype(FB if bold else F, size)


img = Image.new("RGB", (W, H), BG)
d = ImageDraw.Draw(img)
f_title = font(46, True)
f_sub = font(24)
f_mod = font(26, True)
f_pin = font(24)
f_small = font(21)
f_note = font(20)


def txt(x, y, s, f, col, bold=False, anchor=None):
    d.text((x, y), s, font=f, fill=col, anchor=anchor)


def box(x0, y0, x1, y1, outline, fill="white", r=16, width=2):
    d.rounded_rectangle([x0, y0, x1, y1], radius=r, outline=outline, fill=fill, width=width)


def pill(x0, y0, x1, y1, s, fill, outline, color, size=20):
    d.rounded_rectangle([x0, y0, x1, y1], radius=10, outline=outline, fill=fill, width=2)
    txt((x0 + x1) // 2, (y0 + y1) // 2, s, font(size), color, anchor="mm")


def line(points, color, width=4):
    d.line(points, fill=color, width=width)


def dot(x, y, color, r=6):
    d.ellipse([x - r, y - r, x + r, y + r], fill=color)


# ---------------- 标题 / 图例 ----------------
txt(70, 40, "ESP32-S3 药盒接线总图 · 单色屏板（2026-12-25，1.3\" OLED 12864 I2C）", f_title, INK)
txt(72, 106,
    "橙=3.3V　红=5V　深蓝=GND　蓝=I2C（OLED）　紫=I2S（麦克风/功放）　青=单线（DHT/按键/触摸）　金=PWM（舵机）",
    f_sub, MUTED)
txt(72, 146, "正方向：摄像头/天线朝上，两个 USB-C 朝下；只用左边 USB-C（烧录/日志/供电，建议充电宝 5V/2A+）", f_sub, MUTED)

# ---------------- 中央主板 ----------------
BX0, BX1, BY0, BY1 = 830, 1640, 210, 1290
box(BX0, BY0, BX1, BY1, (60, 60, 60), BOARD, r=22, width=3)
d.rounded_rectangle((BX0, BY0, BX1, BY0 + 92), radius=22, fill="#172235")
d.rectangle((BX0, BY0 + 52, BX1, BY0 + 92), fill="#172235")
txt((BX0 + BX1) // 2, BY0 + 34, "ESP32-S3-CAM N16R8", font(30, True), "white", anchor="mm")
txt((BX0 + BX1) // 2, BY0 + 70, "OV3660 板载 · 左边 USB-C", font(20), "#c6d4e6", anchor="mm")

left_rows = [
    ("3V3", ORANGE, "3.3V"),
    ("GND", GND, "地"),
    ("GPIO21", I2C, "OLED SDA"),
    ("GPIO47", I2C, "OLED SCL"),
    ("GPIO1", TEAL, "DHT11 DAT"),
    ("GPIO3", TEAL, "按键 S"),
    ("GPIO14", TEAL, "触摸 OUT"),
]
right_rows = [
    ("GPIO39", PURPLE, "I2S BCLK"),
    ("GPIO40", PURPLE, "I2S LRC"),
    ("GPIO41", PURPLE, "功放 DIN"),
    ("GPIO42", PURPLE, "麦克风 SD"),
    ("GPIO2", GOLD, "SG90 左"),
    ("GPIO45", GOLD, "SG90 中"),
    ("GPIO38", GOLD, "SG90 右"),
]
step = 116
lx, ly0 = 862, 360
rx, ry0 = 1608, 360
for i, (name, col, note) in enumerate(left_rows):
    y = ly0 + i * step
    txt(lx, y, name, f_pin, "white", anchor="lm")
    dot(BX0 - 4, y, col, 6)
for i, (name, col, note) in enumerate(right_rows):
    y = ry0 + i * step
    txt(BX1 - 24, y, name, f_pin, "white", anchor="rm")
    dot(BX1 + 4, y, col, 6)

txt((BX0 + BX1) // 2, BY1 - 46, "43 / 44 留空（CH343 串口）　46 留空（boot 配置脚）　48 不用（板载灯）", f_small, MUTED, anchor="mm")

# ---------------- 左侧模块 ----------------
left_cards = [
    (250, "OLED 12864（4 针 I2C）", "VCC→3V3　GND→GND", "SCL→GPIO47　SDA→GPIO21", I2C),
    (470, "DHT11", "VCC→3V3　GND→GND", "DAT→GPIO1", TEAL),
    (660, "HS-KEY1B 按键", "V→3V3　G→GND", "S→GPIO3（按下低）", TEAL),
    (850, "触摸模块（引脚未确认）", "VCC→3V3（先别上电）", "OUT→GPIO14", TEAL),
]
card_x0, card_x1 = 60, 700
for top, title, l1, l2, col in left_cards:
    box(card_x0, top, card_x1, top + 150, col, "#fbfdff")
    txt(card_x0 + 18, top + 16, title, f_mod, INK)
    txt(card_x0 + 18, top + 64, l1, f_small, MUTED)
    txt(card_x0 + 18, top + 100, l2, f_small, INK)

# 左侧连线：OLED 两根 I2C
line([(card_x1, 250 + 95), (796, 250 + 95), (796, ly0 + 2 * step), (BX0 - 6, ly0 + 2 * step)], I2C, 5)
line([(card_x1, 250 + 120), (778, 250 + 120), (778, ly0 + 3 * step), (BX0 - 6, ly0 + 3 * step)], I2C, 5)
# DHT
line([(card_x1, 470 + 75), (760, 470 + 75), (760, ly0 + 4 * step), (BX0 - 6, ly0 + 4 * step)], TEAL, 4)
# 按键
line([(card_x1, 660 + 75), (742, 660 + 75), (742, ly0 + 5 * step), (BX0 - 6, ly0 + 5 * step)], TEAL, 4)
# 触摸
line([(card_x1, 850 + 75), (724, 850 + 75), (724, ly0 + 6 * step), (BX0 - 6, ly0 + 6 * step)], TEAL, 4)
# 3.3V 轨提示（不再画长线，避免压住图例）
txt(60, 1180, "3.3V / GND 从板子的 3V3、GND 引到面包板 A，再分给 OLED / DHT / 按键 / 触摸 / INMP441", f_note, ORANGE)

# ---------------- 右侧模块 ----------------
right_cards = [
    (250, "MAX98357A + 8Ω 3W 喇叭", "Vin→5V　GND→GND　GAIN/SD 不接", "BCLK→39　LRC→40　DIN→41", PURPLE),
    (470, "INMP441 麦克风", "VDD→3V3（不能 5V）　GND", "SCK→39　WS→40　SD→42　L/R→GND", PURPLE),
    (700, "SG90 ×3（外部 5V）", "红线→5V　棕线→GND（共地）", "黄线：左2 / 中45 / 右38", GOLD),
]
card2_x0, card2_x1 = 1700, 2340
for top, title, l1, l2, col in right_cards:
    box(card2_x0, top, card2_x1, top + 150, col, "#fffdf7")
    txt(card2_x0 + 18, top + 16, title, f_mod, INK)
    txt(card2_x0 + 18, top + 64, l1, f_small, MUTED)
    txt(card2_x0 + 18, top + 100, l2, f_small, INK)

for i, y in enumerate([ry0 + 0 * step, ry0 + 1 * step, ry0 + 2 * step]):
    line([(BX1 + 6, y), (1662 + i * 8, 250 + 100 + (i * 16)), (card2_x0, 250 + 100 + (i * 16))], PURPLE, 4)
line([(BX1 + 6, ry0 + 3 * step), (1668, 470 + 100), (card2_x0, 470 + 100)], PURPLE, 4)
for i, y in enumerate([ry0 + 4 * step, ry0 + 5 * step, ry0 + 6 * step]):
    line([(BX1 + 6, y), (1680 + i * 8, 700 + 70 + i * 22), (card2_x0, 700 + 70 + i * 22)], GOLD, 4)

# ---------------- 底部：供电 ----------------
box(60, 1330, 2340, 1600, (210, 210, 210), "#fafafa")
txt(84, 1348, "供电（这一版的关键）", f_mod, INK)
txt(84, 1392, "① 板子：充电宝 5V/2A+ → 左边 USB-C（笔记本 USB 同时带摄像头+屏会掉压：WiFi 掉线 / 屏不亮）", f_small, (168, 66, 40))
txt(84, 1432, "② 3.3V 模块（OLED / DHT / 按键 / 触摸 / INMP441）：统一从 ESP32 的 3V3 取，绝不接 5V", f_small, MUTED)
txt(84, 1472, "③ 5V 功率件（SG90 ×3 / MAX98357）：独立 5V，与板子共地；不要用板子 3.3V 给舵机", f_small, MUTED)
txt(84, 1512, "④ 上电顺序：先只接 OLED + 摄像头 → 加 DHT/按键 → 最后逐个接舵机（先不装舵臂）", f_small, (168, 66, 40))
txt(84, 1552, "⑤ 彩色屏 ST7789 的 6 根线全部拆掉，不要和 OLED 同时接 GPIO21/47", f_small, (168, 66, 40))

out = "D:/02_AI/02ai_practice/接线图/硬件接线总图-单色屏板-20261225.png"
img.save(out)
print("saved", out, img.size)
