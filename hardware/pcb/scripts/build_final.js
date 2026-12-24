
const uuid = await eda.dmt_Project.createProject(
  'ESP32-S3-CAM-Expansion', 'ESP32-S3-CAM-Expansion', undefined, undefined,
  'ESP32-S3-CAM 语音交互扩展板：为 GOOUUU ESP32-S3-CAM (N16R8) 提供 INMP441 麦克风、MAX98357 功放、TTP223 触摸、红外接收、STM32 串口、5V 电源与备用 GPIO。',
  undefined, EDMT_ProjectFileFormat.EPRJ3
);
if (!uuid) throw new Error('createProject returned undefined');
await eda.dmt_Project.openProject(uuid);
await eda.dmt_Project.waitForReady();
await new Promise(r => setTimeout(r, 2500));
await eda.dmt_Project.waitForReady();
const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const ctx = { projectId: p.uuid, schematicName: b.schematic.name, pageName: b.schematic.page[0].name };
const defs = [["J1", "HDR-F_2.54_1x20P", 190, 500], ["J2", "HDR-F_2.54_1x20P", 400, 500], ["J3", "HDR-F_2.54_1x6P", 130, 270], ["J4", "HDR-F_2.54_1x7P", 320, 270], ["J5", "HDR-F_2.54_1x3P", 500, 270], ["J6", "HDR-F_2.54_1x3P", 650, 270], ["J7", "HDR-F_2.54_1x3P", 790, 270], ["J8", "HDR-F_2.54_1x6P", 930, 270], ["J9", "HDR-F_2.54_1x2P", 1080, 270], ["J10", "KF2EDGK-5.08-2P", 560, 660], ["F1", "MSM200/16_1812L系列FUSE/PTC/2.A/16V/0.8W", 680, 660], ["SW1", "KCD11-2P", 840, 660], ["D1", "SS34", 1000, 660], ["D2", "SS34", 550, 560], ["R1", "0603WAF1001T5E", 740, 560], ["LED1", "LED-0603G-FZ_GREEN", 920, 560], ["C1", "XT470UF10V90RV0079", 1100, 560], ["C2", "CC0603KRX7R9BB104", 600, 460], ["C5", "0805YD106MAT2A", 760, 460], ["C3", "0805YD106MAT2A", 920, 460], ["C4", "CC0603KRX7R9BB104", 1080, 460]];
const placed = [];
for (const [ref, name, x, y] of defs) {
  const rs = await eda.lib_Device.search(name, undefined, undefined, undefined, 5, 1);
  const dev = rs.find(d => d.name === name) || rs[0];
  if (!dev) throw new Error('part not found: ' + name);
  if (dev.name !== name) throw new Error('exact part mismatch for ' + name + ': ' + dev.name);
  if (!dev.symbol || !dev.footprint) throw new Error('missing symbol/footprint for ' + name);
  const r = await eda.sch_SourcePrimitiveComponent.add({ ...ctx, libraryUuid: dev.libraryUuid, name: dev.name, x, y, designator: ref, rotation: 0, mirror: false });
  if (!r.ok) throw new Error(ref + ': ' + JSON.stringify(r.error));
  const g = await eda.sch_SourcePin.getGeometry({ ...ctx, primitiveId: r.value.primitiveId });
  if (!g.ok) throw new Error(ref + ' geom: ' + JSON.stringify(g.error));
  placed.push({ ref, name: dev.name, lcsc: dev.supplierId, id: r.value.primitiveId, x, y, pins: g.value.map(pin => ({ n: pin.pinNumber, x: pin.x, y: pin.y, side: pin.side })) });
}
const netmap = {"J1": {"1": "3V3", "12": "MIC_SD", "13": "SPARE_IO46", "19": "IR_OUT", "20": "DEV_5V0"}, "J2": {"1": "GND", "4": "TOUCH", "5": "AMP_LRC", "7": "SPARE_IO45", "8": "SPARE_IO0", "12": "UART_TX", "13": "UART_RX", "14": "SPARE_IO40", "15": "AMP_DIN", "16": "AMP_BCLK", "17": "MIC_SCK", "18": "MIC_WS"}, "J3": {"1": "3V3", "2": "GND", "3": "MIC_SD", "4": "MIC_WS", "5": "MIC_SCK", "6": "GND"}, "J4": {"1": "5V", "2": "GND", "3": "5V", "4": "GND", "5": "AMP_DIN", "6": "AMP_BCLK", "7": "AMP_LRC"}, "J5": {"1": "3V3", "2": "GND", "3": "TOUCH"}, "J6": {"1": "3V3", "2": "GND", "3": "IR_OUT"}, "J7": {"1": "GND", "2": "UART_TX", "3": "UART_RX"}, "J8": {"1": "SPARE_IO40", "2": "SPARE_IO45", "3": "SPARE_IO46", "4": "SPARE_IO0", "5": "3V3", "6": "GND"}, "J9": {"1": "5V", "2": "GND"}, "J10": {"1": "VIN", "2": "GND"}, "F1": {"1": "VIN", "2": "VF"}, "SW1": {"1": "VF", "2": "VSW"}, "D1": {"1": "5V", "2": "VSW"}, "D2": {"1": "5V", "2": "DEV_5V0"}, "R1": {"1": "5V", "2": "LED_A"}, "LED1": {"1": "GND", "2": "LED_A"}, "C1": {"1": "5V", "2": "GND"}, "C2": {"1": "5V", "2": "GND"}, "C5": {"1": "5V", "2": "GND"}, "C3": {"1": "3V3", "2": "GND"}, "C4": {"1": "3V3", "2": "GND"}};
const wires = [], labels = [];
for (const pl of placed) {
  const mp = netmap[pl.ref] || {};
  for (const pin of pl.pins) {
    const net = mp[pin.n];
    if (!net) continue;
    let endX, rot;
    if (pin.side === 'left') { endX = pin.x - 40; rot = 180; }
    else if (pin.side === 'right') { endX = pin.x + 40; rot = 0; }
    else throw new Error('unsupported pin side ' + pin.side + ' ' + pl.ref + '.' + pin.n);
    wires.push({ ref: pl.ref, pin: pin.n, line: [pin.x, pin.y, endX, pin.y] });
    labels.push({ net, x: endX, y: pin.y, rotation: rot });
  }
}
const texts = [[70, 785, "ESP32-S3-CAM 语音交互扩展板 V1.0"], [70, 762, "GOOUUU ESP32-S3-CAM (ESP32-S3-WROOM-1-N16R8) 载板 | 3.3V 逻辑 | 摄像头/PSRAM/USB 引脚不占用"], [95, 628, "J1 / J2：GOOUUU ESP32-S3-CAM 40P 母座（J1 = 开发板 1–20 脚，J2 = 开发板 21–40 脚；J1 第 1 脚为 3V3，J2 第 1 脚为 GND）"], [560, 700, "5V 输入 / 保护 / 防倒灌（D1、D2 为 SS34；外部 5V 不反灌开发板）"], [560, 615, "F1 = 2A PTC；SW1 = 电源开关；C1 = 470uF/10V；C2/C4 = 100nF；C3/C5 = 10uF"], [560, 525, "DEV_5V0 与外部 5V 均可向 5V 轨供电（经 D2/D1）；3V3 轨由开发板提供"], [70, 335, "外设模块接口（以模块丝印为准；3P 统一为 1=VCC 2=GND 3=OUT）"], [70, 215, "J3 INMP441: VDD/GND/SD/WS/SCK/L-R(GND)   J4 MAX98357: VIN/GND/SD/GAIN/DIN/BCLK/LRC"], [70, 195, "J5 TTP223: 3V3/GND/OUT   J6 IR: 3V3/GND/OUT   J7 STM32 UART: GND/TX/RX (3.3V，交叉接)"], [70, 175, "J8 备用: IO40/IO45/IO46/IO0/3V3/GND   J9: 5V/GND"], [70, 155, "注意: IO38/IO39 与板载 SD 卡复用，用 J7 时不要插 SD 卡；IO45=strapping，IO0=BOOT，IO46 仅输入。"], [70, 135, "MAX98357 模块的喇叭直接接模块自带 SPK+/SPK-；摄像头/PSRAM/USB/UART0/EN 未外接。"], [70, 115, "V1.0 · 2026-12-23 · 设计: Actanwww（AI 辅助）· 嘉立创EDA专业版"]];
let wireOk = 0, labelOk = 0, textOk = 0; const errs = [];
for (const w of wires) { const r = await eda.sch_SourcePrimitiveWire.add({ ...ctx, line: w.line }); if (!r.ok) errs.push({ w, e: r.error }); else wireOk++; }
for (const l of labels) { const r = await eda.sch_SourcePrimitiveAttribute.addNetLabel({ ...ctx, ...l }); if (!r.ok) errs.push({ l, e: r.error }); else labelOk++; }
for (const t of texts) { const r = await eda.sch_SourcePrimitiveText.add({ ...ctx, text: t[2], x: t[0], y: t[1] }); if (!r.ok) errs.push({ t, e: r.error }); else textOk++; }
await eda.sch_Document.save();
const tabId = await eda.dmt_EditorControl.openDocument(b.schematic.page[0].uuid);
await eda.dmt_EditorControl.waitForDocumentReady(tabId);
await new Promise(r => setTimeout(r, 3500));
const net = await eda.sch_ManufactureData.getNetlistFile('ESP32-S3-CAM-Expansion', 'Protel2');
const netText = net ? await net.text() : '';
let drc = null; try { drc = await eda.sch_Drc.check(true, false, true); } catch (e) { drc = 'ERR ' + e.message; }
return { uuid, ctx, placed, wireOk, labelOk, textOk, errs, netName: net && net.name, netText, drc };
