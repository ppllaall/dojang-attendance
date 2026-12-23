// Local stand-in for Supabase: serves docs/ and runs /rest/v1/rpc/* as role anon in a local Postgres.
import http from 'node:http'; import fs from 'node:fs'; import {execFile} from 'node:child_process';
let down=false;
http.createServer((q,r)=>{ let b=''; q.on('data',c=>b+=c).on('end',()=>{
  const u=new URL(q.url,'http://x'); 
  if(u.pathname==='/down'){down=u.search==='?1';return r.end('ok')}
  if(u.pathname.startsWith('/rest/v1/rpc/')){
    if(down)return q.socket.destroy();
    const fn=u.pathname.split('/').pop(), a=JSON.parse(b), lit=v=>v===null?'null':`'${(typeof v==='object'?JSON.stringify(v):String(v)).replaceAll("'","''")}'`;
    const sql=`set role anon; select set_config('request.headers','{"cf-connecting-ip":"1.1.1.1"}',false) \\g /dev/null\nselect public.${fn}(${Object.entries(a).map(([k,v])=>k+'=>'+lit(v)).join(',')});`;
    const c=execFile('psql',['-qAtX','-v','ON_ERROR_STOP=1','-h','/tmp','-U','postgres','att'],{maxBuffer:1e8},(e,o,err)=>{
      r.setHeader('content-type','application/json');
      if(e){r.statusCode=400;return r.end(JSON.stringify({message:(err.match(/ERROR:\s+(.*)/)||[])[1]}))}
      o=o.trim(); if(!o){r.statusCode=204;return r.end()} r.end(o)}); c.stdin.end(sql); return}
  if(u.pathname==='/config.js')return r.end(`window.DOJANG={url:location.origin,key:'k'}`);
  const f='docs'+(u.pathname==='/'?'/index.html':u.pathname);
  if(!fs.existsSync(f)){r.statusCode=404;return r.end()} r.setHeader('content-type',f.endsWith('html')?'text/html':f.endsWith('png')?'image/png':'text/plain'); r.end(fs.readFileSync(f))})}).listen(8099);
