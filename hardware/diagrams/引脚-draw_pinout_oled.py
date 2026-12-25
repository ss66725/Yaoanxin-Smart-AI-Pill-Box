# -*- coding: utf-8 -*-
"""生成 ESP32-S3 药盒接线示意图（引脚分配 + 供电共地）。输出 PNG。"""
from PIL import Image, ImageDraw, ImageFont

W, H = 2400, 2020
BG = "white"
BOARD = (26, 26, 26)
WHITE = "white"
GRAY = (128, 128, 128)
LGRAY = (200, 200, 200)
ORANGE = (230, 126, 34)   # 3.3V
RED = (192, 57, 43)       # 5V
BLACK = (44, 62, 80)      # GND
BLUE = (41, 128, 185)     # SPI
PURPLE = (142, 68, 173)   # I2S
TEAL = (22, 160, 133)     # 单线: DHT/按键/触摸
GOLD = (196, 154, 12)     # PWM

F = "C:/Windows/Fonts/msyh.ttc"
FB = "C:/Windows/Fonts/msyhbd.ttc"


def font(size, bold=False):
    return ImageFont.truetype(FB if bold else F, size)

def draw_caption(xy, s, f, col):
    """把 ⚠ 换成板上可用的图标，避免中文字体缺字显示方框。"""
    """微软雅黑不含 ⚠；用绘制圆圈+感叹号代替，保证导出稳定。"""
    x, y = xy
    if s.startswith("⚠ "):
        d.ellipse([x, y + 2, x + 24, y + 26], outline=col, width=3)
        d.line([x + 12, y + 7, x + 12, y + 17], fill=col, width=3)
        d.ellipse([x + 10, y + 20, x + 14, y + 24], fill=col)
        x += 34
        s = s[2:]
    d.text((x, y), s, font=f, fill=col)


f_title = font(50, True)
f_sub = font(26)
f_pin = font(25)
f_conn = font(24)
f_note = font(22)
f_board = font(30, True)
f_mod = font(27, True)
f_mod2 = font(23)

img = Image.new("RGB", (W, H), BG)
d = ImageDraw.Draw(img)


def text(xy, s, f, fill, anchor=None):
    d.text(xy, s, font=f, fill=fill, anchor=anchor)


def rbox(x0, y0, x1, y1, outline, fill=None, r=14, width=2):
    d.rounded_rectangle([x0, y0, x1, y1], radius=r, outline=outline, fill=fill, width=width)


def arrow(x0, y0, x1, y1, color, width=4):
    d.line([x0, y0, x1, y1], fill=color, width=width)
    # 箭头
    import math
    ang = math.atan2(y1 - y0, x1 - x0)
    L = 16
    for s in (+1, -1):
        d.line([x1, y1, x1 - L * math.cos(ang - s * 0.45), y1 - L * math.sin(ang - s * 0.45)],
               fill=color, width=width)


# ---------------- 标题 ----------------
text((80, 46), "ESP32-S3 药盒接线示意图 · 单色屏板（1.3\" OLED I2C · 正方向：摄像头朝上）", f_title, (20, 20, 20))
text((82, 112),
     "红=5V   橙=3.3V   深蓝=GND   蓝=I2C（OLED SDA/SCL）   紫=I2S（麦克风/功放）   青=单线（DHT/按键/触摸）   金=PWM（舵机）",
     f_sub, GRAY)

# ---------------- Panel A: 引脚分配 ----------------
BX0, BX1 = 760, 1500
BY0, BY1 = 170, 1180
rbox(BX0, BY0, BX1, BY1, (60, 60, 60), BOARD, r=22, width=3)
# 标题区在引脚上方，避免压住第一排引脚
text((BX0 + 30, BY0 + 14), "ESP32-S3-CAM N16R8", f_board, WHITE)
text((BX0 + 30, BY0 + 58), "OV3660 摄像头已板载", f_mod2, (170, 170, 170))

# 方向 = 用户手持照片：摄像头/天线在上、双 USB-C 在下（从摄像头这一面看）。
# 左列从上到下：3V3 … 5V；右列从上到下：TX GPIO43、RX GPIO44 … GND。
left_pins = ["3V3", "EN", "4", "5", "6", "7", "15", "16", "17", "18", "8",
             "3", "46", "9", "10", "11", "12", "13", "14", "5V"]
right_pins = ["TX(43)", "RX(44)", "1", "2", "42", "41", "40", "39", "38", "37",
              "36", "35", "0", "45", "48", "47", "21", "20", "19", "GND"]

# 引脚说明：(颜色, 文本)；None 表示未用
left_conn = {
    "5V": (GRAY, "不用（USB 供电）"),
    "14": (TEAL, "触摸 OUT（电平自动探测）"),
    "3": (TEAL, "按键 S（按下为低）"),
    "3V3": (ORANGE, "面包板A 3.3V 轨"),
}
right_conn = {
    "GND": (BLACK, "两块面包板共地"),
    "21": (BLUE, "OLED SDA"),
    "47": (BLUE, "OLED SCL"),
    "45": (GOLD, "SG90 #2 信号"),
    "39": (PURPLE, "I2S BCLK（共用）"),
    "40": (PURPLE, "I2S LRC（共用）"),
    "41": (PURPLE, "功放 DIN"),
    "42": (PURPLE, "麦克风 SD"),
    "2": (GOLD, "SG90 #1 信号"),
    "38": (GOLD, "SG90 #3 信号（SD_CMD）"),
    "1": (TEAL, "DHT DAT"),
    # ESP32-S3 UART0 默认 U0TXD=GPIO43、U0RXD=GPIO44（板丝印 TX/RX）
    "TX(43)": (GRAY, "留空（CH343 TX）"),
    "RX(44)": (GRAY, "留空（CH343 RX）"),
}

CAM = {"4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "15", "16", "17", "18"}
GRAYRIGHT = {"19": "USB D-", "20": "USB D+", "0": "BOOT", "35": "PSRAM", "36": "PSRAM",
             "37": "PSRAM", "48": "不用（板载灯）", "EN": "复位"}

start_y, step = 278, 43
for i, p in enumerate(left_pins):
    y = start_y + i * step
    c = ORANGE if p == "3V3" else (TEAL if p in ("14", "3") else (GRAY if p in CAM or p in ("5V", "EN") else WHITE))
    d.ellipse([BX0 + 14, y - 9, BX0 + 32, y + 9], fill=c, outline=(90, 90, 90))
    text((BX0 + 44, y), p, f_pin, WHITE, anchor="lm")
    if p in left_conn:
        col, s = left_conn[p]
        text((BX0 - 30, y), s, f_conn, col, anchor="rm")
    elif p in CAM:
        pass
    elif p == "EN":
        text((BX0 - 30, y), "复位", f_conn, GRAY, anchor="rm")

for i, p in enumerate(right_pins):
    y = start_y + i * step
    if p in right_conn:
        col = right_conn[p][0]
    elif p == "GND":
        col = BLACK
    else:
        col = GRAY
    d.ellipse([BX1 - 32, y - 9, BX1 - 14, y + 9], fill=col, outline=(90, 90, 90))
    text((BX1 - 44, y), p, f_pin, WHITE, anchor="rm")
    if p in right_conn:
        text((BX1 + 30, y), right_conn[p][1], f_conn, right_conn[p][0], anchor="lm")
    elif p in GRAYRIGHT:
        text((BX1 + 30, y), GRAYRIGHT[p], f_conn, GRAY, anchor="lm")

# ---- 方向提示图形：摄像头在顶部、两个 USB-C 在底部（与手持照片一致）
cx = (BX0 + BX1) // 2
# 摄像头镜头（中心空白区，不压住两侧引脚）
d.ellipse([cx - 58, 318, cx + 58, 434], outline=(190, 190, 190), width=3)
d.ellipse([cx - 36, 340, cx + 36, 412], outline=(120, 120, 120), width=2)
d.ellipse([cx - 16, 360, cx + 16, 392], outline=(220, 220, 220), width=2)
text((cx, 446), "OV3660 摄像头（板子顶部）", font(22), (205, 205, 205), anchor="ma")
text((cx, 478), "▲ 与手持照片同方向：摄像头 / 天线朝上", font(20), (150, 150, 150), anchor="ma")
# 两个 USB-C 口（板子底部）：左原生 USB、右 CH343
for x0, label, nl1, nl2 in (
        (cx - 170, "USB-C", "左：原生 USB", "烧录 / 供电 / 日志"),
        (cx + 50, "USB-C", "右：CH343", "接屏后不用")):
    d.rounded_rectangle([x0, 940, x0 + 120, 998], radius=16, outline=(190, 190, 190), width=3)
    text((x0 + 60, 969), label, font(20), (210, 210, 210), anchor="mm")
    text((x0 + 60, 1012), nl1, font(20), (210, 210, 210), anchor="ma")
    text((x0 + 60, 1042), nl2, font(18), (170, 170, 170), anchor="ma")
text((cx, 1080), "▼ USB-C ×2 在板子底部", font(20), (150, 150, 150), anchor="ma")

# 摄像头标注（放板下方，避免压住底部引脚）
text((BX0 - 30, BY1 + 18), "左侧 4–18 脚（除 1/3/14 外）摄像头占用，不要重接", f_note, GRAY)
draw_caption((BX0 - 30, BY1 + 48), "⚠ 45 / 38 只接黄色舵机信号线，禁止上拉或接高电平；46 留空", f_note, (170, 60, 40))

# ---------------- Panel B: 供电 ----------------
PY = 1345
text((80, PY - 96), "供电与共地：同一个充电宝的两个 USB 母口，分别负责一块面包板（只共地，不共 5V）",
     f_mod, (20, 20, 20))

# 充电宝
rbox(90, 1400, 430, 1880, (150, 150, 150), (245, 245, 245), r=16)
text((110, 1410), "充电宝", f_mod, (30, 30, 30))
text((110, 1446), "总输出 ≥5V/3A", f_mod2, GRAY)
rbox(120, 1500, 400, 1580, RED, (255, 240, 238), r=10)
text((140, 1540), "USB 口 1", f_mod, RED, anchor="lm")
rbox(120, 1710, 400, 1790, RED, (255, 240, 238), r=10)
text((140, 1750), "USB 口 2", f_mod, RED, anchor="lm")

# ESP32
rbox(520, 1360, 940, 1520, (60, 60, 60), BOARD, r=14)
text((540, 1380), "ESP32-S3 开发板", f_mod, WHITE)
text((540, 1420), "左边 USB-C（烧录/供电）", f_mod2, (200, 200, 200))
text((540, 1456), "3V3 → 面包板A", f_mod2, ORANGE)
arrow(430, 1540, 520, 1440, RED)
arrow(430, 1750, 980, 1750, RED)

# 面包板 A
rbox(1000, 1360, 1700, 1600, ORANGE, (255, 250, 240), r=14)
text((1020, 1374), "面包板 A · 3.3V 逻辑", f_mod, ORANGE)
for i, s in enumerate(["OLED：VCC → 3.3V（SDA=21 SCL=47）",
                       "INMP441：VDD → 3.3V（不能 5V）",
                       "DHT：VCC → 3.3V",
                       "按键 HS-KEY1B：V → 3.3V",
                       "触摸模块：VCC → 3.3V（待确认）"]):
    text((1020, 1416 + i * 33), s, f_mod2, (60, 60, 60))
arrow(940, 1460, 1000, 1430, ORANGE)
text((956, 1402), "3V3", f_note, ORANGE)

# 面包板 B
rbox(1000, 1680, 1700, 1910, RED, (255, 244, 242), r=14)
text((1020, 1694), "面包板 B · 5V 动力", f_mod, RED)
for i, s in enumerate(["SG90 ×3：红线 → 5V，棕线 → GND",
                       "MAX98357：Vin → 5V（默认 9dB）",
                       "470–1000µF 电容并在 5V/GND",
                       "舵机线用短粗线，别走细杜邦线"]):
    text((1020, 1736 + i * 33), s, f_mod2, (60, 60, 60))

# 共地
d.line([1350, 1600, 1350, 1680], fill=BLACK, width=4)
for y in range(1612, 1680, 14):
    d.line([1350, y, 1350, y + 7], fill=BLACK, width=4)
text((1370, 1640), "只共地（GND）· 不共 5V", f_note, BLACK, anchor="lm")

# 底部提示
draw_caption((80, 1940), "⚠ 上电顺序：先只接 ESP32 + OLED → 再接 DHT/按键 → 最后逐个接舵机（先不装舵臂）；务必用充电宝 5V/2A+", f_note, (170, 60, 40))
draw_caption((80, 1978), "⚠ 笔记本 USB 同时带摄像头+屏会掉压（WiFi 掉线/屏不亮）；触摸模块引脚未确认前不要上电", f_note, (170, 60, 40))

img.save("D:/02_AI/02ai_practice/接线示意图-单色屏板-20261225.png")
print("saved 接线示意图-单色屏板-20261225.png", img.size)
