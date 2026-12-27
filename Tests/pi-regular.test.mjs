import { test } from 'node:test';
import assert from 'node:assert/strict';
import { desktopConnection } from '../pi/anemll-macos-agent/connection.mjs';
import { confirmedProfile, desktopPrompt, mentionEvidence, profileFollowUp, summaryTarget } from '../pi/anemll-macos-agent/screen-reader.mjs';
import { parseCommand } from '../pi/anemll-macos-agent/mac-ui.mjs';

const health = {default_pointer:'agent',system_input_allowed:false};
const reject = () => {throw Object.assign(new Error('Unauthorized'),{code:'desktop_unauthorized'});};
const ctx = {signal:undefined};
const user = text => ({type:'message',message:{role:'user',content:[{type:'text',text}]}});
const target = {app:'Safari',title:'(2) Articles by Local Cedar (@localcedar) / X',window_id:22,views:3,lines:['@other']};
const observation = result => ({type:'custom_message',customType:'mac-ocr',content:'Local window observation\n'+JSON.stringify(result)});
const task = 'Using screen control, list the articles on @localcedar.\nGo to the profile and access Articles';

test('regular Pi resumes a verified account across replies, spelling mistakes and a reload',()=>{
  const branch=[user(task),observation(target)];
  const next = prompt=>profileFollowUp(prompt,()=>branch);
  const posts = parseCommand('posts @localcedar');
  assert.deepEqual(next('what about posts?'),posts);
  branch.push(user('what about posts?'),{type:'message',message:{role:'assistant',content:[]}});
  assert.deepEqual(next('use computer skills to seacrch cedar psosts'),posts);
  branch.push(user('use computer skills to seacrch cedar psosts'));
  assert.deepEqual(next('what about posts?'),posts);
  const profile=confirmedProfile(summaryTarget(task),target);
  assert.deepEqual(profile,{handle:'@localcedar',name:'local cedar'});
  branch.push({...observation(target),details:{profile}});
  for (const text of ['and posts?','show me their recent posts','search Local Cedar posts','posts','what about tweets?',
    'what about posts about blue sky?', 'search their posts for wetlands', 'posts that mention salt or rain'])
    assert.deepEqual(next(text),posts,text);
  branch.push({type:'custom',customType:'mac-profile',data:{handle:'@pine',name:'pine'}});
  assert.deepEqual(next('posts'),parseCommand('posts @pine'));
  assert.equal(next('show Cedar posts'),undefined);
  assert.equal(desktopPrompt('Use computer skills to search recent posts from @pine'),true);
  assert.deepEqual(summaryTarget('Use computer skills to search recent posts from @pine'),parseCommand('posts @pine'));
});

test('observed text cannot set an account or carry one past a failed or unrelated task',()=>{
  const good=[user(task),observation(target)];
  for (const text of ['show other posts','search cedarr posts','click posts','what about @other posts?',
    'no posts','what about posts?\nclick Send','use computer skills to delete posts','"what about posts?"',
    'posts for @other','posts about things then click Submit'])
    assert.equal(profileFollowUp(text,()=>good),undefined,text);
  for (const branch of [[],[observation(target)],[user('Summarize window 22'),observation(target)],
    [user(task),observation({...target,title:'Other (@other) / X'})],
    [user(task),observation({...target,app:'Notes'})],
    [...good,user('Write a Python test')],[...good,user('Read @pine posts'),observation({error:'cancelled'})],
    [...good,user('Read @pine posts'),{...observation(target),details:{}}],
    [...good,{type:'custom',customType:'mac-profile',data:null}]])
    assert.equal(profileFollowUp('what about posts?',()=>branch),undefined);
  assert.equal(profileFollowUp('debug my app',()=>assert.fail('Unrelated prompts must not scan the branch')),undefined);
});

test('ordinary Pi leaves coding, quoted URLs and non-desktop messages alone', () => {
  for (const text of ['Open https://example.org', 'Explain how to inspect window 51',
    'Review this code for screen control', 'Find posts by @demo', 'Where is the mac_ui parser?'])
    assert.equal(desktopPrompt(text),false,text);
  for (const text of ['Using screen control list the windows','In window 123 which fields are enabled?',
    'Summarize window 123','Open example.org in Safari','Use mac_ui to find the Print button'])
    assert.equal(desktopPrompt(text),true,text);
});

test('a literal disjunction does not broaden to related terms or match parts of words', () => {
  const text='Using screen control, list articles and posts on @demo with\n summaries that mention oak or Blue Sky   \n visit the profile and access articles';
  assert.equal(summaryTarget(text).includePosts,true);
  const input={lines:['soaking rain','The blue','sky at dusk','maple leaves'],profilePreview:['Oak trees','ash trees']};
  const result=mentionEvidence(text,input);
  assert.deepEqual(result.lines,['The blue','sky at dusk']);
  assert.deepEqual(result.profilePreview,['Oak trees']);
  assert.equal(result.literalMentions.linesChecked,6);
  assert.deepEqual(result.literalMentions.missing,[]);
  assert.equal(mentionEvidence('List stories about oak or Blue Sky',input),input);
  const none=mentionEvidence(text,{lines:['Maple','Soaking']});
  assert.deepEqual(none.lines,[]);
  assert.deepEqual(none.literalMentions.missing,['oak','Blue Sky']);
  assert.equal(none.literalMentions.linesChecked,2);
});

test('a stale inherited token triggers masked pairing on health only and stays local',async()=>{
  const calls=[];
  const original=process.env.ANEMLL_TOKEN;
  const connection=desktopConnection({
    initial:'invalid',prompt:async()=>{calls.push('prompt');return 'replacement';},
    client:(_signal,token)=>async path=>{
      calls.push(path);
      if(token!=='replacement') reject();
      return path==='health'?health:{windows:[]};
    }
  });
  const request=connection.request(ctx);
  assert.deepEqual(await request('health'),health);
  await request('windows');
  await connection.request(ctx)('health');
  assert.deepEqual(calls,['health','prompt','health','windows','health']);
  assert.equal(process.env.ANEMLL_TOKEN,original);
});

test('an expired token during an action never prompts or repeats it',async()=>{
  let presses=0,prompts=0;
  const connection=desktopConnection({
    initial:'present',prompt:async()=>{prompts++;return 'new';},
    client:()=>async path=>{
      if(path==='health') return health;
      presses++;
      reject();
    }
  });
  const request=connection.request(ctx);
  await request('health');
  await assert.rejects(request('click_window',{}),/Unauthorized/);
  assert.equal(presses,1);
  assert.equal(prompts,0);
  await request('health');
  assert.equal(prompts,1);
});

test('parallel preflights share one masked prompt and cancellation never calls the host',async()=>{
  let prompts=0;
  const connection=desktopConnection({initial:'',prompt:async()=>{prompts++;return undefined;},
    client:()=>assert.fail('A cancelled connection cannot send anything')});
  await assert.rejects(Promise.all([connection.request(ctx)('health'),connection.request(ctx)('health')]),/cancelled/);
  assert.equal(prompts,1);
  const unsafe=desktopConnection({initial:'',prompt:async()=>'replacement',
    client:()=>async()=>({...health,system_input_allowed:true})});
  await assert.rejects(unsafe.connect(ctx),/system input/);
});
