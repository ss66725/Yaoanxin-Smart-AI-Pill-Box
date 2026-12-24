const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const pcbUuid = b.pcb.uuid;
const tabId = await eda.dmt_EditorControl.openDocument(pcbUuid);
await eda.dmt_EditorControl.waitForDocumentReady(tabId);
await new Promise(r => setTimeout(r, 1000));
const K = 39.37007874015748;
const mm = (x, y) => [x * K, -y * K];
// target mm from top-left
const target = {
  J1: [32.0, 24.77], J2: [32.0, 50.23], J3: [82.0, 46.0], J4: [82.0, 10.0],
  J5: [64.0, 62.0], J6: [76.0, 62.0], J7: [88.0, 62.0], J8: [65.0, 70.0], J9: [88.0, 70.0],
  J10: [8.0, 8.0], F1: [17.0, 8.0], SW1: [29.0, 8.0], D1: [41.0, 8.0], D2: [48.0, 8.0],
  C1: [58.0, 8.0], C2: [66.0, 8.0], C5: [70.0, 17.0], R1: [46.0, 16.0], LED1: [53.0, 16.0],
  C3: [70.0, 48.0], C4: [70.0, 44.0]
};
const comps = await eda.pcb_PrimitiveComponent.getAll();
const out = { moved: [], missing: [] };
for (const c of comps) {
  const t = target[c.designator];
  if (!t) { out.missing.push(c.designator); continue; }
  const [x, y] = mm(t[0], t[1]);
  await eda.pcb_PrimitiveComponent.modify(c.primitiveId, { x, y, rotation: 0, layer: 1 });
  out.moved.push({ d: c.designator, id: c.primitiveId, x, y });
}
// board outline 100 x 75 mm
const outline = eda.pcb_MathPolygon.createPolygon([0, 0, 'L', 100 * K, 0, 100 * K, -75 * K, 0, -75 * K, 0, 0]);
const ol = await eda.pcb_PrimitivePolyline.create('', 11, outline, 10, false);
out.outline = ol && (ol.primitiveId || (ol.getState_PrimitiveId && ol.getState_PrimitiveId()));
await eda.pcb_Document.save();
await new Promise(r => setTimeout(r, 1500));
// verify pads
const comps2 = await eda.pcb_PrimitiveComponent.getAll();
out.verify = [];
for (const c of comps2) {
  const pads = await eda.pcb_PrimitiveComponent.getAllPinsByPrimitiveId(c.primitiveId);
  out.verify.push({ d: c.designator, x: c.x, y: c.y, rot: c.rotation, n: pads.length, p1: pads[0] ? { x: pads[0].x, y: pads[0].y, net: pads[0].net } : null });
}
return out;
