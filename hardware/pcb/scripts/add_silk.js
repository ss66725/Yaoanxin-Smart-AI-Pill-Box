const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const tabId = await eda.dmt_EditorControl.openDocument(b.pcb.uuid);
await eda.dmt_EditorControl.waitForDocumentReady(tabId);
await new Promise(r => setTimeout(r, 800));
const K = 39.37007874015748;
const texts = [
  [28.0, 58.2, 'ESP32-S3-CAM 语音扩展板 V1.0', 55],
  [33.0, 21.3, 'GOOUUU ESP32-S3-CAM (40P)', 36],
  [10.0, 21.0, '5V IN', 36],
  [82.0, 6.2, 'MAX98357', 36],
  [82.0, 53.6, 'INMP441', 36],
  [64.0, 65.6, 'TTP223', 36],
  [76.0, 65.6, 'IR', 36],
  [88.0, 65.6, 'STM32 UART', 36],
  [65.0, 73.0, 'SPARE IO', 36],
  [88.0, 73.0, '5V OUT', 36]
];
const out = [];
for (const [xm, ym, text, size] of texts) {
  try {
    const t = await eda.pcb_PrimitiveString.create(3, xm*K, -ym*K, text, 'default', size, 6, 5, 0, false, 0, false, false);
    out.push({ text, ok: !!t, id: t && t.primitiveId });
  } catch (e) { out.push({ text, ok: false, err: e.message }); }
}
await eda.pcb_Document.save();
await new Promise(r => setTimeout(r, 1200));
await eda.pcb_Document.zoomToBoardOutline();
await new Promise(r => setTimeout(r, 1500));
const img = await eda.dmt_EditorControl.getCurrentRenderedAreaImage(tabId);
await eda.sys_FileSystem.saveFileToFileSystem('D:/02_AI/02ai_practice/PCB/ESP32-S3-CAM-Expansion/outputs/pcb_silk.png', img);
const drc = await eda.pcb_Drc.check(true, false, false);
const detail = drc ? null : await eda.pcb_Drc.checkDetailed();
return { out, drc, detail: detail && { state: detail.state, total: detail.totalCount, violations: detail.violations && detail.violations.map(v => ({r:v.ruleName,e:v.errorType,p:v.position,o1:v.obj1Type,o2:v.obj2Type})) } };
