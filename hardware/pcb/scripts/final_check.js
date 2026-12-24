const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const out = { projectUuid: p.uuid, projectName: p.name, boardUuid: b.uuid, boardName: b.name, pcbName: b.pcb.name, schName: b.schematic.name, pageName: b.schematic.page[0].name, pcbUuid: b.pcb.uuid };
{
  const page = b.schematic.page[0];
  const tab = await eda.dmt_EditorControl.openDocument(page.uuid);
  await eda.dmt_EditorControl.waitForDocumentReady(tab);
  await new Promise(r => setTimeout(r, 800));
  out.schDrc = await eda.sch_Drc.check(true, false, true);
}
{
  const tab = await eda.dmt_EditorControl.openDocument(b.pcb.uuid);
  await eda.dmt_EditorControl.waitForDocumentReady(tab);
  await new Promise(r => setTimeout(r, 800));
  out.pcbDrc = await eda.pcb_Drc.checkDetailed();
  out.ratline = await eda.pcb_Document.getCalculatingRatlineStatus();
}
return out;
