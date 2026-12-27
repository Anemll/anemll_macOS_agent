import {test} from 'node:test';
import assert from 'node:assert/strict';
import {windowVision} from '../pi/anemll-macos-agent/vision.mjs';
import {parseCommand} from '../pi/anemll-macos-agent/mac-ui.mjs';

const win = {id:321,pid:78,layer:0,app:'Fixture',title:'Private title'};
const health = {default_pointer:'agent',system_input_allowed:false};
const frame = {...win,window_id:321,image_base64:'iVBORw0KGgoAAA=='};
function fixture({start=win,after=start,capture=frame,status=health}={}) {
  const requests=[], payloads=[];
  let index=0;
  const request=async (path,body)=>{
    requests.push([path,body]);
    if (path==='health') return status;
    if (path==='windows') return {windows:[index++ ? after : start]};
    assert.equal(path,'capture');
    return capture;
  };
  const infer=async body=>{
    payloads.push(body);
    return {choices:[{message:{content:'Magnifying glass at left.'}}]};
  };
  return {requests,payloads,request,run:(args,signal)=>windowVision(args,signal,request,infer)};
}

test('only an explicit window vision request can transmit one PNG and its question',async()=>{
  const f=fixture();
  const answer=await f.run('vision 321 Where is Search?');
  assert.equal(answer,'Magnifying glass at left.');
  assert.deepEqual(f.requests.map(([p])=>p),['health','windows','capture','windows']);
  assert.deepEqual(f.requests[2][1],{window_id:321,pid:78,cursor:false,save_to_file:false,
    return_base64:true,ocr:false,max_dimension:1280,resize_mode:'scale'});
  assert.equal(f.payloads.length,1);
  assert.equal(f.payloads[0].model,'qwen4-35b-a3b-m6');
  assert.equal(f.payloads[0].messages[1].content[0].text,'Where is Search?');
  assert.equal(f.payloads[0].messages[1].content[1].image_url.url,'data:image/png;base64,'+frame.image_base64);
  assert.ok(!JSON.stringify(f.payloads).includes(win.title));
  assert.equal(f.payloads[0].tools,undefined);
});

test('model commands cannot opt into vision or pairing, even with the slash prefix',()=>{
  for (const input of ['vision 321','/mac vision 321','connect','/mac connect','/mac /mac vision 321'])
    assert.throws(()=>parseCommand(input),/not available/);
});

test('stale, missing, host, invalid or cancelled targets are never sent to M6',async()=>{
  for (const options of [
    {start:{...win,app:'AnemllAgentHost'}}, {start:{...win,layer:10}},
    {capture:{...frame,pid:88}}, {capture:{...frame,window_id:654}},
    {capture:{...frame,image_base64:''}}, {after:{...win,title:'Different tab'}},
    {after:{...win,id:555}}, {status:{...health,system_input_allowed:true}}
  ]) {
    const f=fixture(options);
    await assert.rejects(f.run('vision 321'));
    assert.equal(f.payloads.length,0);
  }
  const f=fixture();
  for (const args of ['vision','vision Safari','vision 0','vision -1','vision 1234567891011'])
    await assert.rejects(f.run(args),/WINDOW_ID/);
  assert.equal(f.requests.length,0);
  await assert.rejects(f.run('vision 321',AbortSignal.abort()),{name:'AbortError'});
  assert.equal(f.payloads.length,0);
});
