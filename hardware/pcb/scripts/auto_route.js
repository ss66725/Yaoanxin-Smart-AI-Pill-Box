const p = await eda.dmt_Project.getCurrentProjectInfo();
const b = p.data.find(x => x.itemType === 'Board');
const pcbUuid = b.pcb.uuid;
const tabId = await eda.dmt_EditorControl.openDocument(pcbUuid);
await eda.dmt_EditorControl.waitForDocumentReady(tabId);
await new Promise(r => setTimeout(r, 1500));
const start = await eda.pcb_Document.startAutoRouting({ ignoreNets: ['GND'], optimization: 1 });
const jobId = start && (start.jobId || start);
const out = { start, jobId, polls: [] };
if (!jobId) throw new Error('no jobId: ' + JSON.stringify(start));
const t0 = Date.now();
let st = null;
while (Date.now() - t0 < 240000) {
  await new Promise(r => setTimeout(r, 2500));
  st = await eda.pcb_Document.getAutoJobStatus(jobId);
  out.polls.push({ t: Math.round((Date.now() - t0) / 1000), state: st && st.state, progress: st && st.progress });
  if (st && ['completed', 'failed', 'canceled'].includes(st.state)) break;
}
out.status = st;
try { out.log = await eda.pcb_Document.getAutoJobLog(jobId); } catch (e) { out.logErr = e.message; }
await eda.pcb_Document.save();
return out;
