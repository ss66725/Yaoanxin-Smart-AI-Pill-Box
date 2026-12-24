const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const outBase = 'D:/02_AI/02ai_practice/PCB/ESP32-S3-CAM-Expansion/outputs/';
const out = {};
// schematic PDF/SVG
{
  const page = b.schematic.page[0];
  const tab = await eda.dmt_EditorControl.openDocument(page.uuid);
  await eda.dmt_EditorControl.waitForDocumentReady(tab);
  await new Promise(r => setTimeout(r, 1200));
  try {
    const pdf = await eda.sch_ManufactureData.getExportDocumentFile('ESP32-S3-CAM-Expansion-Schematic', 'PDF', undefined, 'Current Schematic Page');
    out.schPdf = pdf ? { name: pdf.name, size: pdf.size, saved: await eda.sys_FileSystem.saveFileToFileSystem(outBase + 'schematic.pdf', pdf) } : null;
  } catch (e) { out.schPdfErr = e.message; }
  try {
    const svg = await eda.sch_ManufactureData.getSvgFile('ESP32-S3-CAM-Expansion-Schematic');
    out.schSvg = svg ? { name: svg.name, size: svg.size, saved: await eda.sys_FileSystem.saveFileToFileSystem(outBase + 'schematic.svg', svg) } : null;
  } catch (e) { out.schSvgErr = e.message; }
}
// PCB docs
{
  const tab = await eda.dmt_EditorControl.openDocument(b.pcb.uuid);
  await eda.dmt_EditorControl.waitForDocumentReady(tab);
  await new Promise(r => setTimeout(r, 1200));
  try {
    const bom = await eda.pcb_ManufactureData.getBomFile('ESP32-S3-CAM-Expansion-BOM', 'xlsx');
    out.bom = bom ? { name: bom.name, size: bom.size, saved: await eda.sys_FileSystem.saveFileToFileSystem(outBase + 'BOM.xlsx', bom) } : null;
  } catch (e) { out.bomErr = e.message; }
  try {
    const pnp = await eda.pcb_ManufactureData.getPickAndPlaceFile('ESP32-S3-CAM-Expansion-PnP', 'xlsx', 'mm');
    out.pnp = pnp ? { name: pnp.name, size: pnp.size, saved: await eda.sys_FileSystem.saveFileToFileSystem(outBase + 'PickAndPlace.xlsx', pnp) } : null;
  } catch (e) { out.pnpErr = e.message; }
  try {
    const net = await eda.pcb_ManufactureData.getNetlistFile('ESP32-S3-CAM-Expansion-Netlist', 'Protel2');
    out.net = net ? { name: net.name, size: net.size, saved: await eda.sys_FileSystem.saveFileToFileSystem(outBase + 'netlist.net', net) } : null;
  } catch (e) { out.netErr = e.message; }
  try {
    const pdf = await eda.pcb_ManufactureData.getPdfFile('ESP32-S3-CAM-Expansion-PCB', 'paged', { displayAttributesAsMenu: true, showOutlineOnly: false }, { show: false });
    out.pcbPdf = pdf ? { name: pdf.name, size: pdf.size, saved: await eda.sys_FileSystem.saveFileToFileSystem(outBase + 'pcb.pdf', pdf) } : null;
  } catch (e) { out.pcbPdfErr = e.message; }
  try {
    const info = await eda.pcb_ManufactureData.getPcbInfoFile('ESP32-S3-CAM-Expansion-Info');
    out.info = info ? { name: info.name, size: info.size, saved: await eda.sys_FileSystem.saveFileToFileSystem(outBase + 'pcb-info.json', info) } : null;
  } catch (e) { out.infoErr = e.message; }
}
return out;
