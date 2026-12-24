const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const tabId = await eda.dmt_EditorControl.openDocument(b.pcb.uuid);
await eda.dmt_EditorControl.waitForDocumentReady(tabId);
await new Promise(r => setTimeout(r, 1000));
const K = 39.37007874015748;
// 1. rip up old power routes
const powerNets = new Set(['5V','3V3','VIN','VF','VSW','DEV_5V0','LED_A','GND']);
const oldLines = (await eda.pcb_PrimitiveLine.getAll()).filter(l => powerNets.has(l.net)).map(l => l.primitiveId);
const oldVias = (await eda.pcb_PrimitiveVia.getAll()).filter(v => powerNets.has(v.net)).map(v => v.primitiveId);
let delL = oldLines.length ? await eda.pcb_PrimitiveLine.delete(oldLines) : null;
let delV = oldVias.length ? await eda.pcb_PrimitiveVia.delete(oldVias) : null;
// 2. move J10, F1, C3, C4
const comps = await eda.pcb_PrimitiveComponent.getAll();
const move = { J10: [10.0, 13.0], F1: [19.0, 8.0], C3: [70.0, 50.5], C4: [70.0, 42.0] };
for (const c of comps) {
  if (move[c.designator]) {
    const [xm, ym] = move[c.designator];
    await eda.pcb_PrimitiveComponent.modify(c.primitiveId, { x: xm * K, y: -ym * K, rotation: 0, layer: 1 });
  }
}
// 3. add power routes
const segs = [
  ['VIN',1,7.46,13.0,7.46,18.5,30], ['VIN',1,7.46,18.5,17.15,18.5,30], ['VIN',1,17.15,18.5,17.15,8.0,30],
  ['VF',1,20.85,8.0,26.5,8.0,30],
  ['VSW',1,31.5,8.0,31.5,12.5,40], ['VSW',1,31.5,12.5,43.4,12.5,40], ['VSW',1,43.4,12.5,43.4,8.0,40],
  ['5V',1,38.6,8.0,38.6,3.0,40], ['5V',1,38.6,3.0,93.0,3.0,40],
  ['5V',1,45.25,3.0,45.25,16.0,20], ['5V',1,46.6,3.0,46.6,8.0,40],
  ['5V',1,55.33,3.0,55.33,8.0,30], ['5V',1,65.3,3.0,65.3,8.0,30],
  ['5V',1,69.0,3.0,69.0,17.0,30], ['5V',1,74.38,3.0,74.38,10.0,30], ['5V',1,79.46,3.0,79.46,10.0,30],
  ['5V',1,93.0,3.0,93.0,60.0,30],
  ['5V',2,93.0,60.0,93.0,66.0,30], ['5V',2,93.0,66.0,86.73,66.0,30], ['5V',2,86.73,66.0,86.73,70.0,30],
  ['DEV_5V0',1,51.4,8.0,51.4,13.0,30], ['DEV_5V0',1,51.4,13.0,58.5,13.0,30], ['DEV_5V0',1,58.5,13.0,58.5,20.0,30],
  ['DEV_5V0',2,58.5,20.0,58.5,25.5,30], ['DEV_5V0',1,58.5,25.5,56.13,25.5,30], ['DEV_5V0',1,56.13,25.5,56.13,24.77,30],
  ['LED_A',1,46.75,16.0,46.75,20.0,20], ['LED_A',1,46.75,20.0,55.5,20.0,20], ['LED_A',1,55.5,20.0,55.5,16.0,20], ['LED_A',1,55.5,16.0,53.8,16.0,20],
  ['3V3',1,7.87,24.77,3.5,24.77,20], ['3V3',1,3.5,24.77,3.5,56.0,20], ['3V3',1,3.5,56.0,58.0,56.0,20],
  ['3V3',2,58.0,56.0,73.46,56.0,20], ['3V3',2,61.46,56.0,61.46,62.0,20], ['3V3',2,73.46,56.0,73.46,62.0,20],
  ['3V3',2,68.81,56.0,68.81,70.0,20], ['3V3',2,69.0,56.0,69.0,42.0,20], ['3V3',2,69.0,46.0,75.65,46.0,20],
  ['3V3',2,69.0,50.5,67.2,50.5,20], ['3V3',2,69.0,42.0,67.5,42.0,20],
  ['3V3',1,67.2,50.5,69.0,50.5,20], ['3V3',1,67.5,42.0,69.3,42.0,20],
  ['GND',1,52.2,16.0,51.0,18.0,20], ['GND',1,60.67,8.0,60.67,11.8,20], ['GND',1,66.7,8.0,66.7,11.8,20],
  ['GND',1,71.0,17.0,71.0,19.2,20], ['GND',1,71.0,50.5,72.2,50.5,20], ['GND',1,70.7,42.0,72.2,42.0,20]
];
const vias = [
  ['3V3',58.0,56.0,12,24], ['3V3',67.2,50.5,12,24], ['3V3',67.5,42.0,12,24],
  ['GND',51.0,18.0,12,24], ['GND',60.67,11.8,12,24], ['GND',66.7,11.8,12,24], ['GND',71.0,19.2,12,24],
  ['GND',72.2,50.5,12,24], ['GND',72.2,42.0,12,24],
  ['DEV_5V0',58.5,20.0,12,24], ['DEV_5V0',58.5,25.5,12,24],
  ['5V',93.0,60.0,12,24]
];
let nL = 0, nV = 0; const errs = [];
for (const s of segs) {
  try { const r = await eda.pcb_PrimitiveLine.create(s[0], s[1], s[2]*K, -s[3]*K, s[4]*K, -s[5]*K, s[6], false); if (!r) errs.push({s,e:'null'}); else nL++; } catch (e) { errs.push({s,e:e.message}); }
}
for (const v of vias) {
  try { const r = await eda.pcb_PrimitiveVia.create(v[0], v[1]*K, -v[2]*K, v[3], v[4]); if (!r) errs.push({v,e:'null'}); else nV++; } catch (e) { errs.push({v,e:e.message}); }
}
const poured = await eda.pcb_PrimitivePour.rebuildAllCopperRegions();
await new Promise(r => setTimeout(r, 2000));
await eda.pcb_Document.save();
await new Promise(r => setTimeout(r, 1500));
const detail = await eda.pcb_Drc.checkDetailed();
return { rippedLines: oldLines.length, rippedVias: oldVias.length, delL, delV, nL, nV, errs, poured: poured && poured.length, detail: detail && { state: detail.state, total: detail.totalCount, violations: detail.violations || [] } };
