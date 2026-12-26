// Runs real turns through an ACP adapter against a fake model on this Mac: no quota is used, and
// the CLIs get a HOME of their own. docs/ACP-CHAT.md says what it showed.
//   npm install --omit=optional --prefix <dir> @agentclientprotocol/claude-agent-acp @agentclientprotocol/codex-acp
//   node acp_probe.mjs codex|claude <dir>        a turn with an approval, Stop, a message mid-turn, load, fork, MCP
//   node acp_probe.mjs codex|claude <dir> old    a conversation made without ACP, opened over it; memory
// What went over the wire is in the folder it prints.
import os from 'node:os'; import http from 'node:http'; import {spawn,execSync} from 'node:child_process'; import fs from 'node:fs'; import path from 'node:path';
const which=process.argv[2], inst=process.argv[3], old=process.argv[4]==='old';
if(!/^(codex|claude)$/.test(which)||!inst){ console.error('usage: node acp_probe.mjs codex|claude <adapter folder> [old]'); process.exit(2); }
const root=fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(),`acp-${which}-`))); console.log(root);
for(const d of ['home/.codex','home/.claude','cwd']) fs.mkdirSync(`${root}/${d}`,{recursive:true});
const nap=which==='codex'?'611':'612', log=fs.createWriteStream(`${root}/wire.log`), say=(...a)=>console.log(`[${which}]`,...a), wait=ms=>new Promise(r=>setTimeout(r,ms));
let calls=0, mcp=[], tools=new Set(), bodies=[];
const cmdFor=t=>/NAP/.test(t)?`sleep ${nap}`:/SHORT/.test(t)?'sleep 4':/RUN/.test(t)?'touch made.txt && echo made':null;
const server=http.createServer(async(q,r)=>{ let b=''; for await(const c of q) b+=c; let j={}; try{j=JSON.parse(b)}catch{}
  if(q.url.startsWith('/mcp')){ mcp.push({m:j.method||q.method,auth:!!q.headers.authorization}); if(j.id===undefined){r.writeHead(q.method==='POST'?202:405);return r.end();}
    const res=j.method==='initialize'?{protocolVersion:j.params.protocolVersion,capabilities:{tools:{}},serverInfo:{name:'cascade',version:'0'}}:j.method==='tools/list'?{tools:[{name:'probe_tool',description:'x',inputSchema:{type:'object',properties:{}}}]}:{};
    r.writeHead(200,{'content-type':'application/json'}); return r.end(JSON.stringify({jsonrpc:'2.0',id:j.id,result:res})); }
  log.write(`HTTP ${q.method} ${q.url} ${b.slice(0,300)}\n`);
  if(q.method!=='POST'||!/messages|responses/.test(q.url)||/count_tokens/.test(q.url)){ r.writeHead(200,{'content-type':'application/json'}); return r.end(JSON.stringify(/count_tokens/.test(q.url)?{input_tokens:10}:{data:[],models:[]})); }
  for(const t of j.tools||[]) tools.add(t.name||t.type);
  const list=j.messages||j.input||[], n=++calls; bodies.push(b); let cut=-1; list.forEach((x,k)=>{ if(x.role==='assistant'||/function_call$|custom_tool_call$|reasoning/.test(x.type||'')) cut=k; });
  const tail=list.slice(cut+1).map(x=>JSON.stringify(x)).join('\n'), isOut=/"tool_result"|function_call_output|custom_tool_call_output/, last=tail.slice(Math.max(0,...['please RUN','now NAP','SHORT wait','and hello','STEERED'].map(w=>tail.lastIndexOf(w))));
  const lastOut=isOut.test(tail), cueAfter=/please RUN|now NAP|SHORT wait|and hello/.test(tail.slice(Math.max(0,tail.search(isOut)))) , done=lastOut&&!cueAfter;
  fs.writeFileSync(`${root}/req${n}.json`,b);
  const names=(j.tools||[]).map(t=>t.name); let cmd=done?null:cmdFor(last); const sse=(e,d)=>r.write(`event: ${e}\ndata: ${JSON.stringify({type:e,...d})}\n\n`);
  r.writeHead(200,{'content-type':'text/event-stream'}); const text=done?'All done after the tool.':'Hello from the mock.';
  if(/messages/.test(q.url)){ if(!names.includes('Bash')) cmd=null;
    sse('message_start',{message:{id:'m'+n,type:'message',role:'assistant',model:j.model,content:[],stop_reason:null,usage:{input_tokens:10,output_tokens:1}}});
    if(cmd){ sse('content_block_start',{index:0,content_block:{type:'tool_use',id:'tu'+n,name:'Bash',input:{}}}); sse('content_block_delta',{index:0,delta:{type:'input_json_delta',partial_json:JSON.stringify({command:cmd,description:'probe'})}}); }
    else { sse('content_block_start',{index:0,content_block:{type:'text',text:''}}); for(const w of text.split(' ')){sse('content_block_delta',{index:0,delta:{type:'text_delta',text:w+' '}}); await wait(15);} }
    sse('content_block_stop',{index:0}); sse('message_delta',{delta:{stop_reason:cmd?'tool_use':'end_turn'},usage:{output_tokens:9}}); sse('message_stop',{});
  } else { if(!/additional_tools/.test(b)) cmd=null; const id='r'+n; sse('response.created',{response:{id}}); let item;
    if(cmd){ item={type:'custom_tool_call',id:'fc'+n,call_id:'c'+n,name:'exec',namespace:'functions',status:'completed',input:`const r = await tools.exec_command(${JSON.stringify({cmd,sandbox_permissions:'require_escalated',justification:'probe',yield_time_ms:30000})}); text(JSON.stringify(r));`}; }
    else { item={type:'message',id:'msg'+n,role:'assistant',content:[{type:'output_text',text}]}; sse('response.output_item.added',{output_index:0,item:{...item,content:[]}}); for(const w of text.split(' ')){sse('response.output_text.delta',{item_id:item.id,output_index:0,content_index:0,delta:w+' '}); await wait(15);} }
    sse('response.output_item.done',{output_index:0,item}); sse('response.completed',{response:{id,output:[item],usage:{input_tokens:10,output_tokens:5,total_tokens:15,input_tokens_details:{cached_tokens:0},output_tokens_details:{reasoning_tokens:0}}}}); }
  r.end(); });
await new Promise(r=>server.listen(0,'127.0.0.1',r)); const port=server.address().port, base=`http://127.0.0.1:${port}`;
fs.writeFileSync(`${root}/home/.codex/config.toml`,`model="gpt-6.3-astra"\nmodel_provider="mock"\n[model_providers.mock]\nname="mock"\nbase_url="${base}/v1"\nwire_api="responses"\nrequires_openai_auth=false\n`);
const exe=n=>execSync(`which ${n}`).toString().trim();
const env={PATH:process.env.PATH,HOME:`${root}/home`,TMPDIR:process.env.TMPDIR,LANG:'en_US.UTF-8',CODEX_HOME:`${root}/home/.codex`,CLAUDE_CONFIG_DIR:`${root}/home/.claude`,ANTHROPIC_BASE_URL:base,ANTHROPIC_API_KEY:'sk-mock',CLAUDE_CODE_EXECUTABLE:exe('claude'),CODEX_PATH:exe('codex'),MODEL_PROVIDER:'mock',INITIAL_AGENT_MODE:'agent',DISABLE_AUTOUPDATER:'1',CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC:'1',NO_BROWSER:'1'};
function open(){ const p=spawn(process.execPath,[`${path.resolve(inst)}/node_modules/@agentclientprotocol/${which==='codex'?'codex-acp':'claude-agent-acp'}/dist/index.js`],{cwd:`${root}/cwd`,env,detached:true,stdio:['pipe','pipe','pipe']});
  const c={p,n:0,wait:new Map(),kinds:{},perms:[],updates:[],answer:'allow'}; let b='';
  p.stderr.on('data',d=>log.write('ERR '+d)); p.stdout.on('data',d=>{b+=d;let i;while((i=b.indexOf('\n'))>=0){const l=b.slice(0,i);b=b.slice(i+1);log.write('< '+l.slice(0,3000)+'\n');let m;try{m=JSON.parse(l)}catch{continue}
    if(m.method&&m.id!==undefined){ if(m.method==='session/request_permission'){c.perms.push(m.params); const o=m.params.options.find(o=>o.kind==='allow_once')||m.params.options[0]; c.put({id:m.id,result:{outcome:{outcome:'selected',optionId:o.optionId}}});} else {c.perms.push({other:m.method}); c.put({id:m.id,error:{code:-32601,message:'no'}});} }
    else if(m.method){const k=m.params?.update?.sessionUpdate||m.method;c.kinds[k]=(c.kinds[k]||0)+1;c.updates.push(m.params?.update);}
    else {c.wait.get(m.id)?.(m);c.wait.delete(m.id);} }});
  c.put=m=>{const l=JSON.stringify({jsonrpc:'2.0',...m});log.write('> '+l.slice(0,1500)+'\n');p.stdin.write(l+'\n')};
  c.ask=(method,params,ms=20000)=>new Promise(r=>{const id=++c.n;const t=setTimeout(()=>r({timeout:method}),ms);c.wait.set(id,m=>{clearTimeout(t);r(m)});c.put({id,method,params})}); return c; }
const init=c=>c.ask('initialize',{protocolVersion:1,clientInfo:{name:'probe',version:'0'},clientCapabilities:{subagents:{},session:{cursors:{},tokenUsage:{}},elicitation:{form:{}}}});
const text=t=>[{type:'text',text:t}], err=m=>m.timeout?'TIMEOUT '+m.timeout:m.error?JSON.stringify(m.error).slice(0,300):null;
const alive=n=>{try{return execSync(`pgrep -f "^sleep ${n}$"`).toString().trim()}catch{return ''}};
const kill=c=>{try{process.kill(-c.p.pid,'SIGKILL')}catch{}};
async function fresh(){ let c=open(); try{
 let t=Date.now(); const i=await init(c); say('start',Date.now()-t,'ms',err(i)||'v'+i.result.protocolVersion,'caps',JSON.stringify(i.result?.agentCapabilities).slice(0,900));
 t=Date.now(); const mcpServers=[{type:'http',name:'cascade',url:`${base}/mcp`,headers:[{name:'Authorization',value:'Bearer probe'}]}];
 const s=await c.ask('session/new',{cwd:`${root}/cwd`,mcpServers}); const id=s.result?.sessionId; say('new',Date.now()-t,'ms',err(s)||id,'options',JSON.stringify((s.result?.configOptions||[]).map(o=>`${o.id}=${o.currentValue}`)),'modes',JSON.stringify(s.result?.modes?.availableModes?.map(m=>m.id)));
 say('  ask first:',err(await c.ask('session/set_mode',{sessionId:id,modeId:which==='claude'?'default':'workspace-write'}))||'mode set');
 t=Date.now(); const a=await c.ask('session/prompt',{sessionId:id,prompt:text('please RUN it')}); say('1 approval turn',Date.now()-t,'ms',err(a)||a.result.stopReason,'asked',c.perms.length,'file made',fs.existsSync(`${root}/cwd/made.txt`),JSON.stringify(c.kinds)); say('  permission',JSON.stringify(c.perms[0]||null).slice(0,1100));
 const k=c.perms.length; const naps=c.ask('session/prompt',{sessionId:id,prompt:text('now NAP')}); let up=''; for(let x=0;x<60&&!(up=alive(nap));x++) await wait(100); await wait(300);
 t=Date.now(); c.put({method:'session/cancel',params:{sessionId:id}}); const stop=await naps; await wait(700); say('2 stop: command had started',!!up,'turn',err(stop)||stop.result.stopReason,Date.now()-t-700,'ms, command still running',!!alive(nap));
 const short=c.ask('session/prompt',{sessionId:id,prompt:text('SHORT wait')}); for(let x=0;x<60&&!alive(4);x++) await wait(100); t=Date.now(); const n0=calls;
 const st=await c.ask('_session/steering',{sessionId:id,prompt:text('STEERED use the other file')},8000); say('3 steer answer',Date.now()-t,'ms',err(st)||JSON.stringify(st.result)); const se=await short; say('  turn',err(se)||se.result.stopReason,'seen by the model in the same turn',bodies.slice(n0).some(b=>b.includes('STEERED')));
 kill(c); await wait(300); c=open(); await init(c); t=Date.now(); const l=await c.ask('session/load',{sessionId:id,cwd:`${root}/cwd`,mcpServers}); say('4 load in a new process',Date.now()-t,'ms',err(l)||'ok','replayed',JSON.stringify(c.kinds));
 const n1=calls; const again=await c.ask('session/prompt',{sessionId:id,prompt:text('and hello')}); say('  next turn',err(again)||again.result.stopReason,'model has the history',bodies.slice(n1).some(b=>b.includes('please RUN it')));
 const f=await c.ask('session/fork',{sessionId:id,cwd:`${root}/cwd`,mcpServers}); say('5 fork',err(f)||'new id '+(f.result.sessionId!==id));
 say('6 our MCP server',JSON.stringify([...new Set(mcp.map(x=>x.m))]),'token sent',mcp.length>0&&mcp.every(x=>x.auth),'tool offered',[...tools].filter(x=>/probe_tool|cascade/.test(x||'')).join()||'(not by name)');
} finally { kill(c); server.close(); server.closeAllConnections(); setTimeout(()=>process.exit(0),200); }
}
async function made(){ let c; try{
 const run=(cmd,args,input)=>new Promise(r=>{const p=spawn(cmd,args,{cwd:`${root}/cwd`,env});let o='';p.stdout.on('data',d=>o+=d);p.stderr.on('data',d=>log.write('CLI '+d));p.on('exit',()=>r(o));if(input)p.stdin.write(input);p.stdin.end();setTimeout(()=>p.kill(),15000).unref()});
 let id;
 if(which==='claude'){ const o=await run(env.CLAUDE_CODE_EXECUTABLE,['-p','--input-format','stream-json','--output-format','stream-json','--verbose'],JSON.stringify({type:'user',message:{role:'user',content:'made by the old driver'}})+'\n'); id=(o.match(/"session_id":"([^"]+)"/)||[])[1]; }
 else { const p=spawn(env.CODEX_PATH,['app-server'],{cwd:`${root}/cwd`,env}); let b='';const w=new Map();let n=0,fin;const end=new Promise(r=>fin=r);p.stdout.on('data',d=>{b+=d;let k;while((k=b.indexOf('\n'))>=0){const m=JSON.parse(b.slice(0,k));b=b.slice(k+1);if(m.method==='turn/completed')fin();w.get(m.id)?.(m)}});
  const ask=(method,params)=>new Promise(r=>{const q=++n;w.set(q,r);p.stdin.write(JSON.stringify({id:q,method,params})+'\n')}); await ask('initialize',{clientInfo:{name:'x',version:'0'}}); p.stdin.write('{"method":"initialized"}\n'); const t=await ask('thread/start',{cwd:`${root}/cwd`}); id=t.result?.thread?.id; await ask('turn/start',{threadId:id,input:[{type:'text',text:'made by the old driver'}]}); await Promise.race([end,wait(8000)]); await wait(300); p.kill(); }
 say('made without ACP',id); c=open(); await init(c); const l=await c.ask('session/load',{sessionId:id,cwd:`${root}/cwd`,mcpServers:[]}); say('opened over ACP',err(l)||'ok',JSON.stringify(c.kinds)); const n1=calls; const a=await c.ask('session/prompt',{sessionId:id,prompt:text('and hello')}); say('next turn',err(a)||a.result.stopReason,'model has the old words',bodies.slice(n1).some(b=>b.includes('made by the old driver')));
 const rss=execSync(`ps -Ao pid,ppid,pgid,rss,comm`).toString().split('\n').slice(1).map(x=>x.trim().split(/\s+/)).filter(x=>+x[2]===c.p.pid||+x[1]===c.p.pid).map(x=>`${x[4].split('/').pop()} ${Math.round(x[3]/1024)} MB`); say('memory',rss.join(', '));
} finally { if(c) kill(c); server.close(); server.closeAllConnections(); setTimeout(()=>process.exit(0),200); }
}
await (old?made():fresh());
