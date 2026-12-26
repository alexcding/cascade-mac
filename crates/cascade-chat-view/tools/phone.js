const push=(c,p)=>window.nativeChat.push(c,p), B=window.__b;
const th=B.thread('s',1,false); th.messages[0].text='Show me **everything** with `code` please'; th.messages[1].text=md;
document.getElementById('chat').style.zoom = 20/18;
push('context',{threadId:'s',projectId:th.projectId,cwd:'/Users/me/project',projectName:'project',readOnly:true,nativeScrollButton:true,appearance:dark?'dark':'light',locale:'en-US',chatFontSizePx:18,surface:dark?'#000000':'#ffffff'});
push('providers',[]); push('thread',{kind:'snapshot',snapshot:{snapshotSequence:1,thread:th}});
await new Promise(r=>setTimeout(r,3500));
const root=[...document.querySelectorAll('.chat-markdown')].find(e=>e.querySelector('h1'));
if(!root) return 'no root: '+document.body.innerText.slice(0,300);
{let s=root.parentElement;while(s&&getComputedStyle(s).overflowY!=='auto'&&getComputedStyle(s).overflowY!=='scroll')s=s.parentElement;if(s){s.scrollTop=0;await new Promise(r=>setTimeout(r,400))}}
const R=root.getBoundingClientRect(), out=[];
const P=['fontSize','lineHeight','fontWeight','fontFamily','color','backgroundColor','margin','padding','borderRadius','borderLeft','borderBottom','letterSpacing'];
const show=(n,e)=>{ if(!e){out.push(n+': none');return} const s=getComputedStyle(e),b=e.getBoundingClientRect(); out.push(n+': ['+[b.left-R.left,b.top-R.top,b.width,b.height].map(v=>v.toFixed(1)).join(', ')+'] '+P.map(p=>p+'='+s[p]).join('; ')); };
out.push('root left '+R.left+' width '+R.width);
const q=s=>root.querySelector(s);
show('root',root);
for(const s of ['h1','h2','h3','h4','p','strong','em','del',':not(pre)>code','p a[href^="https"]','p a[href^="https"] svg','p a[href^="https"] img','ul','ul>li','ul ul','ol','.task-list-item','.chat-markdown-task-checkbox','blockquote','blockquote[data-github-alert]','.markdown-alert-title','.markdown-alert-title svg','blockquote[data-github-alert="warning"]','.chat-markdown-table','.chat-markdown-table__action','table','th','td','.chat-markdown-codeblock','.chat-markdown-codeblock__header','.chat-markdown-codeblock__lang','.chat-markdown-codeblock__action','.chat-markdown-codeblock__action svg','.chat-markdown-codeblock__body pre','.chat-markdown-codeblock__body code','.chat-markdown-codeblock__file-name','.chat-markdown-codeblock__file-dir','hr','.katex']) show(s,q(s));
const chip=[...root.querySelectorAll('p *')].find(e=>e.textContent==='main.rs'); let c=chip; while(c&&c.parentElement&&c.parentElement.textContent==='main.rs') c=c.parentElement; show('chip',c); out.push('chipHTML '+(c?c.outerHTML.slice(0,1500):''));
out.push('linkHTML '+q('p a[href^="https"]')?.outerHTML.slice(0,900));
const tok={}; root.querySelectorAll('.chat-markdown-codeblock__body span').forEach(e=>{ if(!e.childElementCount&&e.textContent.trim()) (tok[getComputedStyle(e).color]??=[]).push(e.textContent.trim()) }); out.push('tokens '+JSON.stringify(tok));
const user=[...document.querySelectorAll('.chat-markdown--user')][0]; let u=user; for(let i=0;u&&i<6;i++){show('user^'+i,u);u=u.parentElement}
const cs=getComputedStyle(root); for(const v of ['--border','--foreground','--muted-foreground','--info','--success','--warning','--destructive','--status-merged','--info-foreground','--color-token-text-link-foreground','--app-user-message-background','--app-chat-code-surface','--app-font-size-chat-code','--font-chat-code-family','--text-chat-sm','--primary']) out.push(v+' '+cs.getPropertyValue(v));
return out.join('\n');
