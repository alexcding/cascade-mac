(() => {
const REPLY = "Here is **a detailed answer** with `inline code`, a [link](https://alma.now) and more prose so the paragraph wraps across several lines in the chat column.\n\n1. First item with some words\n2. Second item\n3. Third item\n\n| Name | Value |\n|---|---|\n| alpha | 1 |\n| beta | 2 |\n\n```go\nfunc main() {\n\tfor i := 0; i < 10; i++ {\n\t\tfmt.Println(i)\n\t}\n}\n```\n\nAnd a closing paragraph.";
const B = window.__b = {};
const raf = () => new Promise(r => requestAnimationFrame(r));
const painted = async () => { await raf(); await new Promise(r => { const c = new MessageChannel(); c.port1.onmessage = r; c.port2.postMessage(0); }); };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const at = i => new Date(Date.UTC(2026, 9, 5, 10, 0, 0) + i * 1000).toISOString();
let seq = 1;
B.thread = (id, turns, live) => {
  const messages = [];
  for (let i = 0; i < turns; i++) {
    messages.push({ attachments: [], createdAt: at(i * 10), dispatchMode: "queue", dispatchOrigin: "user", id: `${id}-u${i}`, role: "user", source: "native", startsNewTurn: true, streaming: false, text: `Question number ${i} about something? ${i === turns - 1 ? "mark-" + id : ""}`, turnId: null, updatedAt: at(i * 10) });
    messages.push({ createdAt: at(i * 10 + 5), id: `assistant:${id}-a${i}`, role: "assistant", source: "native", streaming: false, text: REPLY, turnId: `${id}-turn${i}`, updatedAt: at(i * 10 + 5) });
  }
  const turn = `${id}-turn${turns}`;
  if (live) messages.push({ attachments: [], createdAt: at(turns * 10), dispatchMode: "queue", dispatchOrigin: "user", id: `${id}-un`, role: "user", source: "native", startsNewTurn: true, streaming: false, text: "Stream please", turnId: null, updatedAt: at(turns * 10) });
  const base = structuredClone(window.__fixture.done.thread);
  Object.assign(base, { id, title: id, messages, activities: [], checkpoints: [], runtimeMode: "full-access", createdAt: at(0), updatedAt: at(turns * 10) });
  const last = turns - 1;
  base.latestTurn = live ? { turnId: turn, state: "running", requestedAt: at(turns * 10), startedAt: at(turns * 10), completedAt: null, assistantMessageId: null }
    : { turnId: `${id}-turn${last}`, state: "completed", requestedAt: at(last * 10), startedAt: at(last * 10), completedAt: at(last * 10 + 5), assistantMessageId: `assistant:${id}-a${last}` };
  Object.assign(base.session, { threadId: id, status: live ? "running" : "ready", activeTurnId: live ? turn : null, runtimeMode: "full-access" });
  return base;
};
const threads = {};
B.answer = (method, p) => {
  switch (method) {
    case "orchestration.getThreadDetailSnapshot": return { snapshotSequence: seq, thread: threads[p.threadId] };
    case "orchestration.dispatchCommand": return { sequence: seq };
    case "provider.listModels": return { models: [{ slug: "sonnet", name: "Claude Sonnet" }] };
    case "provider.getComposerCapabilities": return { provider: p.provider, supportsSkillMentions: false, supportsSkillDiscovery: false, supportsNativeSlashCommandDiscovery: true, supportsPluginMentions: false, supportsPluginDiscovery: false, supportsRuntimeModelList: true };
    case "provider.listCommands": return { commands: [] };
    case "provider.listSkills": return { skills: [] };
    case "provider.listAgents": return { agents: [] };
    case "provider.listPlugins": return { marketplaces: [] };
    case "projects.searchEntries": return { entries: [], truncated: false };
    case "projects.resolveWorkspaceFileReferences": return { relativePaths: p.relativePaths.map(() => null) };
  }
};
B.onPost = m => {
  if (m.kind !== "request") return;
  const result = B.answer(m.method, m.params);
  setTimeout(() => window.nativeChat.reply(m.id, result === undefined ? { ok: false, error: { message: "not served", code: "unavailable" } } : { ok: true, result }), 0);
};
const push = (c, p) => window.nativeChat.push(c, p);
B.show = async (id, turns, live) => {
  const thread = threads[id] ??= B.thread(id, turns, live);
  const mark = live ? "Stream please" : "mark-" + id, t = performance.now();
  push("context", { threadId: id, projectId: thread.projectId, cwd: "/Users/me/project", projectName: "project", appearance: "light", locale: "en-US", readOnly: false, chatFontSizePx: 13, homeDir: "/Users/me" });
  if (!B.prov) { B.prov = 1; push("providers", [{ provider: "claudeAgent", instanceId: "claudeAgent", driver: "claudeAgent", displayName: "Claude", enabled: true, status: "ready", available: true, authStatus: "authenticated", checkedAt: at(0) }]); }
  push("thread", { kind: "snapshot", snapshot: { snapshotSequence: seq, thread } });
  const sc = () => document.querySelector("[data-chat-scroll-container]");
  const shown = () => { const s = sc(); if (!s || !s.textContent.includes(mark)) return false; const r = s.getBoundingClientRect(); const w = [...s.querySelectorAll("p,div")].filter(e => !e.childElementCount && e.textContent.includes(live ? mark : "closing paragraph")); return w.some(e => { const b = e.getBoundingClientRect(); return b.height > 0 && b.top < r.bottom && b.bottom > r.top; }); };
  while (!shown()) { if (performance.now() - t > 8000) throw Error("not shown " + id + " " + document.body.innerText.slice(0, 400)); await raf(); }
  await painted();
  return performance.now() - t;
};
const frames = async fn => { const f = []; let last = performance.now(), on = true; (async () => { while (on) { await raf(); const n = performance.now(); f.push(n - last); last = n; } })(); await fn(); on = false; f.sort((a, b) => a - b); return { frames: f.length, p50: f[f.length >> 1], p95: f[Math.floor(f.length * .95)], max: f.at(-1), over20: f.filter(x => x > 20).length, over34: f.filter(x => x > 34).length }; };
B.stream = (id, n = 200, per = 2, gap = 30) => frames(async () => {
  const when = threads[id].latestTurn.startedAt.replace(/\.000Z$/, '.500Z');
  const words = (REPLY + "\n\n").repeat(4).match(/[^ ]* ?/g).filter(Boolean), turn = threads[id].latestTurn.turnId, t0 = performance.now();
  for (let i = 0; i < n; i++) {
    let text = ''; for (let k = 0; k < per; k++) text += words[(per * i + k) % words.length]; seq++;
    push("thread", { kind: "event", event: { aggregateId: id, aggregateKind: "thread", causationEventId: null, commandId: "c" + seq, correlationId: "c" + seq, eventId: crypto.randomUUID(), metadata: {}, occurredAt: when, sequence: seq, type: "thread.message-sent", payload: { threadId: id, messageId: `assistant:${id}-new`, role: "assistant", source: "native", streaming: true, text, turnId: turn, createdAt: when, updatedAt: when } } });
    await sleep(Math.max(0, t0 + (i + 1) * gap - performance.now()));
  }
});
B.scroll = () => frames(async () => { const s = document.querySelector("[data-chat-scroll-container]"); B.top0 = s.scrollTop; let blank = 0;
  for (let i = 0; i < 600; i++) { s.scrollTop += (Math.floor(i / 150) % 2 ? 40 : -40); await raf(); } B.top1 = s.scrollTop; });
B.info = () => { const s = document.querySelector("[data-chat-scroll-container]"); return { h: s.scrollHeight, v: s.clientHeight, w: innerWidth, nodes: document.querySelectorAll("*").length, top0: B.top0, top1: B.top1, tail: s.innerText.slice(-90) }; };
})();
