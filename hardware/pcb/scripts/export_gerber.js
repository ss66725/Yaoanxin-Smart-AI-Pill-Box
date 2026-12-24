const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const tab = await eda.dmt_EditorControl.openDocument(b.pcb.uuid);
await eda.dmt_EditorControl.waitForDocumentReady(tab);
await new Promise(r => setTimeout(r, 1000));
const g = await eda.pcb_ManufactureData.getGerberFile('ESP32-S3-CAM-Expansion-Gerber');
if (!g) return { gerber: null };
const saved = await eda.sys_FileSystem.saveFileToFileSystem('D:/02_AI/02ai_practice/PCB/ESP32-S3-CAM-Expansion/outputs/gerber.zip', g);
return { gerber: { name: g.name, size: g.size, type: g.type }, saved };
