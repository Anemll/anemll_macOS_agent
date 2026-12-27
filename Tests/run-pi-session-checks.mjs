// Requires the Pi CLI. Exercise the installed extension through a real Pi
// session with isolated storage and loopback fixtures for both services.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createInterface } from 'node:readline';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomUUID } from 'node:crypto';

const home = mkdtempSync(join(tmpdir(),'pi-session-'));
const root = fileURLToPath(new URL('../',import.meta.url));
const agent = join(home,'.pi/agent');
const key = randomUUID();
let turn = 0, calls = 0;
const captures = [], model = [];
const server = createServer(async (req,res) => {
  let text = '';
  for await (const part of req) text += part;
  const body = JSON.parse(text || '{}');
  if (req.url === '/v1/chat/completions') {
    assert.ok(++calls < 10,'unexpected model loop');
    model.push(body);
    const blocked = turn === 4 && body.tools;
    const delta = blocked ? {tool_calls:[{index:0,id:'call_test',type:'function',
      function:{name:'mac_ui',arguments:JSON.stringify({command:'/mac posts @other 4'})}}]} : {content:'Done'};
    res.writeHead(200,{'Content-Type':'text/event-stream'});
    const chunk = (delta,finish_reason=null) => res.write('data: '+JSON.stringify({
      id:'fixture',object:'chat.completion.chunk',model:'fixture',created:1,
      choices:[{index:0,delta,finish_reason}]
    })+'\n\n');
    chunk({role:'assistant',...delta});
    chunk({},blocked ? 'tool_calls' : 'stop');
    return res.end('data: [DONE]\n\n');
  }
  assert.equal(req.headers.authorization,'Bearer '+key);
  const win={app:'Safari',id:turn ? 322 : 321,pid:77,layer:0,bounds:{w:650,h:750},
    title:(turn ? '' : 'Articles by ')+'Local Cedar (@localcedar) / X'};
  const target={pid:win.pid,window_id:win.id};
  const reply = value=>res.end(JSON.stringify(value));
  if (req.url==='/health') return reply({default_pointer:'agent',system_input_allowed:false,guarded_links:true});
  if (req.url==='/windows') return reply({windows:[win]});
  assert.equal(body.window_id,win.id);
  if (req.url==='/scroll_window') {
    assert.equal(body.pointer,'agent');
    return reply({...target,pointer:'agent',action:'AXSetScrollValue',previous_value:0,requested_value:0});
  }
  assert.equal(req.url,'/capture');
  assert.ok(body.ocr && !body.return_base64 && !body.save_to_file);
  captures.push(win.id);
  return reply({...target,app:win.app,title:win.title,ocr:[{text:turn ? 'New timeline' : 'Old article'}]});
});

let pi;
try {
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const host='http://127.0.0.1:'+server.address().port;
  const env={HOME:home,PATH:process.env.PATH,PI_OFFLINE:'1',PI_CODING_AGENT_DIR:agent,
    ANEMLL_HOST:host,ANEMLL_TOKEN:key};
  execFileSync('./install-skill.sh',['--pi'],{cwd:root,env});
  writeFileSync(join(agent,'models.json'),JSON.stringify({providers:{fixture:{
    baseUrl:host+'/v1',api:'openai-completions',apiKey:'local',models:[{id:'fixture'}]
  }}}));
  writeFileSync(join(agent,'settings.json'),JSON.stringify({defaultProvider:'fixture',defaultModel:'fixture'}));
  pi=spawn('pi',['--mode','rpc'],{cwd:home,env,timeout:20000,stdio:['pipe','pipe','inherit']});
  const stream=createInterface({input:pi.stdout})[Symbol.asyncIterator]();
  const prompts=['Using screen control, list articles on @localcedar. Go to the profile and access Articles.',
    'what about posts?', 'use computer skills to seacrch cedar psosts', '/mac posts',
    'Using screen control, check an unspecified account', 'Hello'];
  for (const message of prompts) {
    const start=model.length;
    pi.stdin.write(JSON.stringify({type:'prompt',message})+'\n');
    for (;;) {
      const event=await stream.next();
      assert.ok(!event.done,'Pi closed or timed out during '+message);
      const row=JSON.parse(event.value);
      assert.notEqual(row.type,'extension_error',row.error);
      if (row.type==='response') assert.ok(row.success,row.error);
      if (row.type==='agent_end') break;
    }
    const sent=model.slice(start);
    assert.equal(sent.length,turn===4 ? 2 : 1,message);
    if (turn<4) {
      const payload=JSON.stringify(sent[0].messages);
      assert.ok(!sent[0].tools && !payload.includes(key));
      assert.ok(payload.includes(turn ? 'New timeline' : 'Old article'));
      if (turn) assert.ok(!payload.includes('Old article'));
    } else if (turn===4) {
      assert.ok(sent[0].tools && !sent[1].tools);
      assert.match(JSON.stringify(sent[1].messages),/No matching account/);
    } else assert.ok(sent[0].tools.some(t=>t.function.name==='mac_ui'));
    turn++;
  }
  assert.deepEqual(captures,[321,322,322,322]);
  console.log('Passed six Pi turns including follow-ups, slash command, one blocked call and normal chat.');
} finally {
  pi?.kill();
  server.close();
  rmSync(home,{recursive:true,force:true});
}
