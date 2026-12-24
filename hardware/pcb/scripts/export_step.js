const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const tab = await eda.dmt_EditorControl.openDocument(b.pcb.uuid);
await eda.dmt_EditorControl.waitForDocumentReady(tab);
await new Promise(r => setTimeout(r, 1000));
const s = await eda.pcb_ManufactureData.get3DFile('ESP32-S3-CAM-Expansion-3D', 'step', ['Component Model'], 'Outfit', true);
if (!s) return { step: null };
const saved = await eda.sys_FileSystem.saveFileToFileSystem('D:/02_AI/02ai_practice/PCB/ESP32-S3-CAM-Expansion/outputs/3D.step', s);
return { step: { name: s.name, size: s.size, type: s.type }, saved };
