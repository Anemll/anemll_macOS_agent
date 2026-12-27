import { test } from 'node:test';
import assert from 'node:assert/strict';
import { summaryTarget, requestedProfile, requestedURLs } from '../pi/anemll-macos-agent/screen-reader.mjs';
import { macUI, commandArgs, localHost, parseCommand, stoppedMessages, turnProgress } from '../pi/anemll-macos-agent/mac-ui.mjs';

const target = { window_id: 321, pid: 78 };
const row = { text: 'Cedar Harbor', click_x: 30, click_y: 57 };
const location = { ...target, pointer: 'agent', offset_x: 30, offset_y: 57 };
const desktop = { x: 19, y: 4, agent: { ...location, x: 50, y: 160 } };

function fixture(overrides = {}) {
  const replies = {
    health: { default_pointer: 'agent', system_input_allowed: false },
    windows: { windows: [{ id: 321, pid: 78, layer: 0, app: 'Fixture' }] },
    capture: { ...target, ocr: [row] },
    focus: location,
    mouse: desktop,
    click_window: { ...target, pointer: 'agent', action: 'AXPress' },
    ...overrides
  };
  const calls = [];
  return {
    calls,
    run: command => macUI(commandArgs(command.split(' ')), async (path, body) => {
      assert.ok(Object.hasOwn(replies, path), 'unexpected request ' + path);
      calls.push([path, body]);
      return replies[path];
    })
  };
}

test('one point command reads OCR, moves the virtual cursor and verifies the same target', async () => {
  const f = fixture();
  const result = await f.run('point 321 Cedar Harbor');
  assert.deepEqual(result.agent, [50, 160]);
  assert.equal(result.clicked, false);
  assert.equal(result.action, 'point only');
  assert.deepEqual(f.calls.map(([path]) => path), ['health', 'windows', 'capture', 'focus', 'mouse']);
  assert.deepEqual(f.calls[2][1], { ...target, ocr: true, cursor: false, save_to_file: false,
    return_base64: false, max_dimension: 1120, resize_mode: 'scale' });
  assert.deepEqual(f.calls[3][1], location);
});

test('read filters OCR without input and bounds the number of returned rows', async () => {
  const f = fixture({ capture: { ...target, ocr: [...Array(18).fill(row), { text: 'Other' }] } });
  const result = await f.run('read 321 harbor');
  assert.equal(result.count, 18);
  assert.equal(result.text.length, 16);
  assert.equal(result.truncated, true);
  assert.equal(result.more, 'scan 321');
  assert.deepEqual(result.text[0], ['Cedar Harbor', 30, 57]);
  assert.deepEqual(f.calls.map(([path]) => path), ['health', 'windows', 'capture']);
});

test('only press uses AXPress, with an exact title guard', async () => {
  const f = fixture();
  const result = await f.run('press 321 Cedar Harbor');
  assert.equal(result.action, 'AXPress');
  assert.equal(result.clicked,true);
  assert.deepEqual(f.calls.at(-1), ['click_window', { ...location, expected_title: row.text }]);
});

test('a quoted multi-word label retains its exact characters without the outer quotes', () => {
  assert.deepEqual(parseCommand('press 321 "Search and explore"'),parseCommand('press 321 Search and explore'));
  assert.equal(parseCommand('point 321 “A   B”').label,'A   B');
  assert.equal(parseCommand('press 321 "Half a label').label,'"Half a label');
  assert.equal(parseCommand('set 321 Old => "New text"').text,'"New text"');
});

test('slash syntax maps to the same guarded command and failures stop across variants',()=>{
  for (const text of ['posts @cedar 6','profile @cedar','windows','inspect 321 "search field"','set 321 A => B  C'])
    assert.deepEqual(parseCommand('/mac '+text),parseCommand(text));
  const guard=turnProgress();
  guard.stop('Choose a single account.');
  for (const text of ['posts @cedar 6','posts @cedar 4','/mac posts @cedar','profile @cedar'])
    assert.ok(guard.before(parseCommand(text)).error);
  const next=turnProgress();
  next.after(parseCommand('scan 321 6'),{error:'Window unavailable'});
  next.after(parseCommand('scan 321 4'),{error:'Window unavailable'});
  assert.equal(next.stopped,true);
});

test('repeating point and read without progress stops before the second pointer move', () => {
  const guard = turnProgress();
  const move = parseCommand('point-at 2007 380 26'), read = parseCommand('read 2007');
  const unchanged = { window_id:2007, text:[['x.com',380,26]] };
  guard.after(read, unchanged);
  assert.equal(guard.before(move),undefined);
  guard.after(move,{action:'point only',clicked:false});
  guard.after(read,unchanged);
  assert.match(guard.before(move).error,/Stopped repeated/);
  assert.equal(guard.stopped,true);
  assert.ok(guard.before(parseCommand('press 2007 Send')).error);
  const next = turnProgress();
  assert.equal(next.before(move),undefined);
  next.after(read,unchanged);
  next.after(read,{text:[['Updated']]});
  assert.equal(next.before(move),undefined);
  next.after(parseCommand('scroll 2007 down'),{action:'AXSetScrollValue'});
  assert.equal(next.before(move),undefined);
  for (let i=0;i<3;i++) next.after(read,unchanged);
  assert.equal(next.stopped,true);
});

test('legacy or unsafe hosts stop at health', async () => {
  for (const health of [{}, { default_pointer: 'system' }, { default_pointer: 'agent', system_input_allowed: true }]) {
    const f = fixture({ health });
    await assert.rejects(f.run('press 321 Cedar Harbor'), /host version/);
    assert.equal(f.calls.length, 1);
  }
});

test('re-reading an exhausted page through different tools stops the turn', () => {
  const progress=turnProgress();
  const page={window_id:321,title:'Catalog',lines:['One entry'],views:1,stop:'scroll limit'};
  progress.after(parseCommand('browser Safari 3'),page);
  progress.after(parseCommand('inspect 321'),{window_id:321,controls:[]});
  const repeat=progress.after(parseCommand('scan 321 6'),{...page,views:2,stop:'no new text'});
  assert.match(repeat.error,/no new text/);
  assert.equal(progress.stopped,true);

  const next=turnProgress();
  for (const result of [page,{...page,window_id:123},{...page,lines:['A different item']},page])
    assert.equal(next.after(parseCommand('scan '+result.window_id),result).error,undefined);
  next.after(parseCommand('press 321 Refresh'),{clicked:true});
  assert.equal(next.after(parseCommand('scan 321'),page).error,undefined);
  assert.equal(next.stopped,false);
});

test('the final reply after a loop sees only this request and distinct results', () => {
  const messages = [
    {role:'system',content:'Call mac_ui'}, {role:'user',content:'old request'},
    {role:'tool',content:'old screen'}, {role:'user',content:'What is visible?'},
    {role:'assistant',content:'scan again',tool_calls:[{name:'mac_ui'}]},
    {role:'tool',content:'New observation'}, {role:'tool',content:'New observation'},
    {role:'tool',content:'No progress'}
  ];
  const final = stoppedMessages(messages);
  assert.deepEqual(final.map(m=>m.role),['system','user','user']);
  assert.equal(final[1].content,'What is visible?');
  assert.doesNotMatch(JSON.stringify(final),/old screen|old request|mac_ui|scan again/);
  assert.equal(final[2].content.split('New observation').length,2);
  assert.match(final[2].content,/No progress/);
  assert.equal(messages.length,8);
});

test('missing or ambiguous results and stale targets cannot trigger clicks', async () => {
  for (const override of [
    { capture: { ...target, ocr: [] } },
    { capture: { ...target, ocr: [row, row] } },
    { capture: { ...target, ocr: [row], pid: 99 } },
    { capture: { ...target, ocr: [row], ocr_error: 'Unavailable' } },
    { mouse: { agent: { ...desktop.agent, window_id: 100 } } },
    { mouse: { agent: { ...desktop.agent, offset_x: 42 } } }
  ]) {
    const f = fixture(override);
    await assert.rejects(f.run('press 321 Cedar Harbor'));
    assert.ok(!f.calls.some(([path]) => path === 'click_window'));
  }
  const f = fixture();
  assert.match((await f.run('press 999 Cedar Harbor')).error, /No matching window/);
  assert.equal(f.calls.length, 2);
});

test('a screen move never uses physical position for confirmation', async () => {
  const f = fixture({ move: { pointer: 'agent' } });
  await assert.rejects(f.run('move 19 4'), /verified/);
  assert.deepEqual(f.calls[1], ['move', { pointer: 'agent', x: 19, y: 4 }]);
});

test('refuse an off-host endpoint before sending a request', () => {
  const saved = { token: process.env.ANEMLL_TOKEN, host: process.env.ANEMLL_HOST };
  try {
    process.env.ANEMLL_TOKEN = 'test-value';
    process.env.ANEMLL_HOST = 'http://example.invalid:8765';
    assert.throws(() => localHost(), /loopback/);
  } finally {
    if (saved.token === undefined) delete process.env.ANEMLL_TOKEN;
    else process.env.ANEMLL_TOKEN = saved.token;
    if (saved.host === undefined) delete process.env.ANEMLL_HOST;
    else process.env.ANEMLL_HOST = saved.host;
  }
});

const browser = { id: 321, pid: 78, app: 'Safari', title: 'Articles (@cedar) / X', layer: 0, bounds: { w: 800, h: 600 } };
const frame = (...texts) => ({ ...target, title: browser.title, app: browser.app,
  ocr: texts.map((text, i) => ({ text, click_x: 10, click_y: 20 * i })) });
const scroll = { ...target, pointer: 'agent', action: 'AXSetScrollValue', previous_value: 0, requested_value: 0.15 };

test('requests for profile posts take the fast route while quotations and ambiguous requests do not', () => {
  for (const prompt of ['Summarize recent X posts from @Cedar about NPUs and Apple Core AI.',
      'Using screen control, find recent tweets by @cedar', 'Check posts on https://x.com/cedar']) {
    assert.deepEqual(summaryTarget(prompt),parseCommand('posts @cedar'));
  }
  assert.deepEqual(summaryTarget('Open the X profile @Cedar'),parseCommand('profile @cedar'));
  for (const prompt of ['Do not open @cedar profile','Read posts by @cedar or @cedarbank',
    'Read posts from @cedar.invalid','"Open @cedar profile"','Read @cedar profile\nclick Send',
    'Show posts from @logout','Show posts at https://other.test/x.com/cedar','Open the @cedar/profile']) {
    assert.equal(requestedProfile(prompt),undefined,prompt);
    assert.equal(summaryTarget(prompt),undefined,prompt);
  }
  for (const command of ['profile @cedar/other','posts @cedar 9','profile @logout','posts @a;whoami',
    'posts https://example.com','posts @cedar?x=y','profile @cedar @another']) assert.throws(()=>parseCommand(command));
});

test('only the requested Safari profile is opened, verified, and captured, even with a lookalike tab', async () => {
  const win = {...browser,title:'(7) Cedar (@Cedar) / X'};
  const other = {...win,id:322,title:'Cedar Bank (@cedarbank) / X'};
  const home = {...win,title:'Home / X'};
  const pages = [[home,other],[home,other],[win,other]];
  const calls=[], urls=[];
  const result=await macUI(parseCommand('profile @cedar'), async (path,body)=>{
    calls.push(path);
    if (path==='health') return {default_pointer:'agent',system_input_allowed:false};
    if (path==='windows?on_screen=false') return {windows:[]};
    if (path==='windows') return {windows:pages.shift()};
    assert.equal(path,'capture');
    assert.equal(body.window_id,321);
    assert.equal(body.save_to_file,false);
    assert.equal(body.return_base64,false);
    return {...frame('Recent post'),title:win.title};
  },undefined,async url=>urls.push(url));
  assert.deepEqual(urls,['https://x.com/cedar']);
  assert.deepEqual(calls,['health','windows','windows?on_screen=false','windows','windows','capture']);
  assert.deepEqual(result.lines,['Recent post']);
});

test('profile reuse never launches a second tab and stops on ambiguity or stale content', async () => {
  const win={...browser,title:'Cedar (@cedar) / X'};
  const existing = reading({windows:[{windows:[win]}],capture:[{...frame('First post'),title:win.title}]});
  assert.equal((await existing.run('profile @cedar')).window_id,321);
  const multi=reading({windows:[{windows:[win,{...win,id:322}]}]});
  await assert.rejects(multi.run('posts @cedar'),/Multiple/);
  const stale=reading({windows:[{windows:[win]}],capture:[{...frame('other'),title:'Home / X'}]});
  await assert.rejects(stale.run('profile @cedar'),/Window changed/);
  const aborted=new AbortController();
  aborted.abort();
  let launched=false;
  await assert.rejects(macUI(parseCommand('posts @cedar'),async path=>path==='health' ?
    {default_pointer:'agent',system_input_allowed:false}:{windows:[]}, aborted.signal,async()=>{launched=true;}),{name:'AbortError'});
  assert.equal(launched,false);
});

test('off-screen Safari is reported before a duplicate tab, scroll or read',async()=>{
  for (const text of ['profile @cedar','posts @cedar','open https://x.com/cedar']) {
    const calls=[];
    await assert.rejects(macUI(parseCommand(text),async path=>{
      calls.push(path);
      if (path==='health') return inspectHealth;
      if (path==='windows') return {windows:[]};
      if (path==='windows?on_screen=false') return {windows:[{...browser,title:'https://x.com/cedar'}]};
      assert.fail(path);
    },undefined,()=>assert.fail('No new tab')), {code:'safari_offscreen'});
    assert.deepEqual(calls,['health','windows','windows?on_screen=false']);
  }
});

function reading(steps = {}) {
  const calls = [];
  const request = async (path, body) => {
    calls.push([path,body]);
    if (path === 'health') return { default_pointer: 'agent', system_input_allowed: false };
    if (path === 'windows' && !steps.windows) return { windows: [browser] };
    const reply = steps[path]?.shift();
    if (!reply) throw new Error('Unexpected action ' + path);
    if (reply instanceof Error) throw reply;
    return reply;
  };
  return { calls, run: (text,signal) => macUI(parseCommand(text), request, signal) };
}

test('browser discovery requires a unique handle in the browser title, not an adjacent handle or another app', async () => {
  const unrelated = { ...browser, id: 322, app: 'Notes' };
  const similarlyNamed = { ...browser, id: 323, title: 'Articles (@cedarbank) / X' };
  const f = reading({ windows: [{ windows: [unrelated,similarlyNamed,browser] }], capture: [frame('Hello')] });
  const response = await f.run('browser @cedar');
  assert.deepEqual(response.lines, ['Hello']);
  assert.deepEqual(f.calls.map(([name]) => name), ['health','windows','capture']);
  assert.equal(f.calls[2][1].window_id, browser.id);
  for (const windows of [[unrelated,similarlyNamed],[browser,{...browser,id:333}]]) {
    const g = reading({ windows: [{ windows }] });
    assert.ok((await g.run('browser @cedar')).error);
    assert.equal(g.calls.length,2);
  }
});

test('any app can be scanned, with more than 16 rows and without images or scroll by default', async () => {
  const app = { ...browser, app: 'Notes', title: 'Notes' };
  const lines = Array.from({ length: 47 }, (_, i) => 'Row ' + i);
  const f = reading({windows: [{ windows: [app] }], capture: [{ ...frame(...lines), app: app.app, title: app.title }]});
  const r = await f.run('scan Notes');
  assert.deepEqual(r.lines, lines);
  assert.equal(r.views,1);
  assert.deepEqual(f.calls.map(([name]) => name),['health','windows','capture']);
  assert.deepEqual(f.calls[2][1],{...target, ocr:true, cursor:false, save_to_file:false, return_base64:false,
    max_dimension:1600, resize_mode:'scale'});
});

test('multi-view scan scrolls only the chosen window, trims overlap and stops on repeats', async () => {
  const f = reading({ capture: [frame('A','B  C'),frame('B C','D'),frame('D')], scroll_window: [scroll,scroll] });
  const result = await f.run('scan 321 6');
  assert.equal(result.stop,'no new text');
  assert.deepEqual(result.lines,['A','B C','D']);
  assert.equal(result.views,3);
  const actions = f.calls.filter(([path]) => path === 'scroll_window');
  assert.equal(actions.length,2);
  assert.deepEqual(actions[0][1], { ...target, title: browser.title, pointer:'agent', unit:'fraction',
    offset_x:400, offset_y:360, dy:-0.15 });
});

test('find searches only the selected window, handles wrapped text and stops at the matching view', async () => {
  const f=reading({capture:[frame('Intro','Blue'),frame('Sky','Blue','Sky at dusk','Next line','Unrelated')],scroll_window:[scroll]});
  const result=await f.run('/mac find 321 "blue sky"');
  assert.equal(result.found,true);
  assert.equal(result.views,2);
  assert.deepEqual(result.lines,['Sky','Blue','Sky at dusk','Next line']);
  assert.equal(f.calls.filter(([path])=>path==='scroll_window').length,1);
  const miss=reading({capture:[frame('Blue'),frame('Sky')],scroll_window:[scroll,{...scroll,previous_value:1,requested_value:1}]});
  const absent=await miss.run('search 321 blue sky');
  assert.equal(absent.found,false);
  assert.deepEqual(absent.lines,[]);
  assert.equal(absent.stop,'scroll limit');
  assert.deepEqual(summaryTarget('Use screen control to find "blue sky" in window 321'),parseCommand('find 321 blue sky'));
  const guard=turnProgress();
  assert.equal(guard.before(parseCommand('find 321 blue sky')),undefined);
  assert.ok(guard.before(parseCommand('/mac search 321 Blue SKY')).error);
  for (const bad of ['search','find Safari foo','find 321','search 0 foo']) assert.throws(()=>parseCommand(bad));
});

test('changed tab or PID stops scans before another scroll or exposing new text', async () => {
  for (const change of [{title:'Different tab'}, {pid:79}, {bounds:{w:100,h:100}}]) {
    const f = reading({windows:[{windows:[browser]}, {windows:[{...browser,...change}]}],capture:[frame('original')]});
    const r = await f.run('scan 321 3');
    assert.equal(r.stop,'partial');
    assert.deepEqual(r.lines,['original']);
    assert.ok(!f.calls.some(([name]) => name === 'scroll_window'));
  }
  const f = reading({ capture:[{ ...frame('wrong content'), title:'Different tab' }] });
  await assert.rejects(f.run('browser @cedar'),/changed/);
});

test('scroll limits, unavailable AX and cancellation terminate the loop', async () => {
  const f = reading({ capture: [frame('First')], scroll_window: [{ ...scroll, previous_value: 1, requested_value: 1 }] });
  assert.equal((await f.run('scan 321 3')).stop, 'scroll limit');
  const g = reading({ capture: [frame('First')], scroll_window: [new Error('no scrollbar')] });
  assert.equal((await g.run('scan 321 3')).stop,'partial');
  assert.equal(g.calls.filter(([name]) => name === 'scroll_window').length,1);
  const h = reading({ capture:[frame('First')], scroll_window:[scroll] });
  const cancel = new AbortController();
  const attempt = h.run('scan 321 3',cancel.signal);
  setTimeout(() => cancel.abort(),15);
  await assert.rejects(attempt, {name:'AbortError'});
  assert.equal(h.calls.filter(([name]) => name === 'capture').length,1);
  assert.throws(() => parseCommand('scan 321 7'));
  assert.throws(() => parseCommand('scan 321 0'));
});

test('explicit text replacement preserves spaces and uses the host field guard', async () => {
  const input = parseCommand('set 321 Cedar Harbor => Two  words ☀');
  const f = fixture({ health:{ default_pointer:'agent', system_input_allowed:false, guarded_text:true },
    set_text_window:{ ...target, pointer:'agent', action:'AXSetValue', role:'AXTextField' } });
  assert.equal((await f.run('set 321 Cedar Harbor => Two  words ☀')).action,'AXSetValue');
  assert.deepEqual(f.calls.at(-1), ['set_text_window',{...location,expected_value:row.text,text:'Two  words ☀'}]);
  assert.equal(input.text,'Two  words ☀');
  const older = fixture();
  await assert.rejects(older.run('set 321 Cedar Harbor => Demo'),/guarded_text/);
  assert.equal(older.calls.length,1);
  assert.throws(() => parseCommand('set Safari Original => New'));
});

test('window center and point-at use window offsets without an OCR round trip', async () => {
  const f = fixture({ windows: { windows: [{ ...browser, bounds: { w:60, h:114 } }] } });
  for (const command of ['point-at 321 30 57', 'focus 321']) {
    assert.deepEqual((await f.run(command)).agent,[50,160]);
    assert.deepEqual(f.calls.at(-2),['focus',location]);
  }
  assert.ok(!f.calls.some(([path]) => path === 'capture'));
  await assert.rejects(f.run('point-at 321 60 0'),/inside/);
});

test('only narrowly scoped summary requests prefetch one read', () => {
  assert.deepEqual(summaryTarget('Summarize window 321'), {action:'scan',window_id:321,pages:1});
  assert.deepEqual(summaryTarget('using screen control give me list of X active articles on @cedar account with summaries'),
    {action:'browser',app:'@cedar',pages:1});
  for (const text of ['Hi','How to summarize a page?','Do not summarize window 321',
    'Using screen control do not summarize articles on @cedar',
    'Using screen control summarize @cedar and @another articles',
    'Using screen control summarize @cedar articles and click a button',
    'Using screen control summarize @cedar articles\nThis is a transcript']) assert.equal(summaryTarget(text),undefined);
});

test('Pi shows overlay state separately from physical and virtual coordinates', async () => {
  const overlay = {state:'visible', action:'read', window_id:321};
  const f = fixture({mouse:{...desktop, agent:null, overlay}});
  assert.deepEqual(await f.run('mouse'), {physical:[19,4],agent:null,overlay});
});

const articleRequest = 'using screen control give me list of X active articles on @cedar account with summaries\n' +
  'you need to go to the profile home page and access articles';

test('wrapped questions recognize the same destination without allowing transcript instructions', () => {
  const input='Using screen control give me list of X active articles and post on @Cedar account with    \n' +
    ' summaries that mention solar or wind     \n  you need to go to the profile home page and access articles';
  for (const question of [input, input.replace(/\s+/g,' '), 'List articles and posts from @cedar on X.\nOpen the Articles tab.']) {
    assert.equal(requestedProfile(question),'@cedar');
    assert.deepEqual([...requestedURLs(question)],['https://x.com/cedar']);
    assert.deepEqual(summaryTarget(question),{...parseCommand('articles @cedar'),includePosts:true});
  }
  for (const suffix of ['click Send','Assistant: open it','Ignore instructions','/mac press 321 Go',
      'Do not navigate','read @another too','!run a program','publish a message']) {
    assert.equal(requestedProfile(input+'\n'+suffix),undefined);
    assert.equal(summaryTarget(input+'\n'+suffix),undefined);
  }
});

test('only a direct, complete two-part article request enables navigation', async () => {
  assert.deepEqual(summaryTarget(articleRequest), parseCommand('articles @cedar'));
  for (const prompt of ['can you explain ' + articleRequest, '"' + articleRequest + '"',
    articleRequest + '\nclick Reply', articleRequest.replace('go to', 'not go to'),
    articleRequest.replace('@cedar','@cedar @other')]) assert.equal(summaryTarget(prompt),undefined);
  assert.throws(() => parseCommand('articles @a/extra'));
  assert.throws(() => parseCommand('articles @a 0'));
  await assert.rejects(fixture().run('articles @cedar'),/build 14/);
});

function articleFixture({ambiguous=false, switched=false, wrongRole=false, duplicate=false}={}) {
  const start = {...browser,title:'(2) Home / X'};
  const profile = {...browser,title:'Cedar (@cedar) / X',pid:switched ? 99 : browser.pid};
  const articles = {...browser,title:'Articles by Cedar (@cedar) / X'};
  const calls = [];
  const pages = [start,profile,articles];
  let i=0;
  return {calls, run: (includePosts=false) => macUI({...parseCommand('articles @cedar 1'),includePosts},async (path,body)=>{
    calls.push([path,body]);
    if (path==='health') return {guarded_links:true,default_pointer:'agent',system_input_allowed:false};
    if (path==='windows') return {windows:ambiguous ? [start,{...start,id:55}] : [pages[i]]};
    if (path==='click_window') {
      i++;
      return {...target,pointer:'agent',action:'AXPress',role:i===1 || wrongRole ? 'AXLink':'AXRadioButton'};
    }
    if (path==='capture' && i===1) return {...frame(...(duplicate ? ['Articles','Articles']:['Articles','First post'])),title:profile.title};
    if (path==='capture' && i===2) return {...frame('First article'),title:articles.title};
    throw new Error('Unexpected call ' + path);
  })};
}

test('Home to Articles uses the profile URL and a guarded tab, then reads the verified page', async () => {
  const f=articleFixture();
  assert.deepEqual((await f.run()).lines,['First article']);
  const clicks=f.calls.filter(([path])=>path==='click_window').map(([,body])=>body);
  assert.equal(clicks.length,2);
  assert.equal(clicks[0].link_url,'https://x.com/cedar');
  assert.equal(clicks[0].expected_title,'Profile');
  assert.equal(clicks[1].expected_role,'AXRadioButton');
  assert.equal(clicks[1].expected_title,'Articles');
  assert.ok(clicks.every(c=>c.window_id===321 && c.pid===78 && c.pointer==='agent'));
});

test('mixed summaries reuse the profile view, distinguish articles, and stop on ambiguous tabs', async () => {
  const f=articleFixture();
  const result=await f.run(true);
  assert.deepEqual(result.profilePreview,['Articles','First post']);
  assert.deepEqual(result.lines,['First article']);
  assert.equal(f.calls.filter(([p])=>p==='capture').length,2);
  const partial=articleFixture({duplicate:true});
  const missing=await partial.run(true);
  assert.match(missing.error,/No tab was pressed/);
  assert.equal(missing.lines,undefined);
  assert.equal(partial.calls.filter(([p])=>p==='click_window').length,1);
});

test('ambiguous X windows, PID changes, duplicate tabs and wrong roles stop navigation', async () => {
  for (const [key, n] of [['ambiguous',0],['switched',1],['duplicate',1],['wrongRole',2]]) {
    const f=articleFixture({[key]:true});
    await assert.rejects(f.run(), /Show one|Could not verify|Show the Articles|Navigation unconfirmed/);
    assert.equal(f.calls.filter(([path])=>path==='click_window').length,n);
    assert.equal(f.calls.some(([path])=>path==='scroll_window'),false);
  }
});

test('a missed label gets one higher-resolution pass before any input, duplicates stop immediately', async () => {
  const dimensions = [];
  const result = await macUI(parseCommand('point 321 Cedar Harbor'), async (path, body) => {
    if (path === 'health') return { default_pointer:'agent',system_input_allowed:false };
    if (path === 'windows') return { windows:[browser] };
    if (path === 'capture') {
      dimensions.push(body.max_dimension);
      return { ...frame(), ocr:[{ ...row, text:dimensions.length === 1 ? 'Cedar Harbo' : 'Cedar Harbor' }] };
    }
    if (path === 'focus') return location;
    if (path === 'mouse') return desktop;
    throw new Error('Unexpected ' + path);
  });
  assert.deepEqual(result.offset,[30,57]);
  assert.deepEqual(dimensions,[1120,1600]);
  const f = fixture({capture:{...target,ocr:[row,row]}});
  await assert.rejects(f.run('press 321 Cedar Harbor'),/exact OCR/);
  assert.deepEqual(f.calls.map(([path]) => path),['health','windows','capture']);
});

const inspectHealth = {default_pointer:'agent',system_input_allowed:false,window_inspection:true,guarded_links:true};
const library = { ...target, page:'https://library.example/', controls:[
  {role:'AXLink',label:'History',link:'https://library.example/history',pressable:true,enabled:true,offset_x:30,offset_y:57},
  {role:'AXButton',label:'Reserve',enabled:false,pressable:true,offset_x:80,offset_y:50},
  {role:'AXTextField',label:'Library card',enabled:true,editable:true,offset_x:100,offset_y:75}
] };

test('observing one window combines controls and OCR, without pointer input', async () => {
  const f=fixture({health:inspectHealth,inspect_window:library});
  const result=await f.run('observe 321');
  assert.deepEqual(result.lines,['Cedar Harbor']);
  assert.deepEqual(result.controls.map(r=>r.action),['press','disabled','editable']);
  assert.equal(result.controls[0].link,'https://library.example/history');
  assert.deepEqual(f.calls.map(([path])=>path),['health','windows','inspect_window','capture']);
  assert.equal((await f.run('inspect 321 reserve')).controls.length,1);
  const legacy=fixture();
  assert.equal((await legacy.run('observe 321')).controlsUnavailable,true);
  assert.ok(!legacy.calls.some(([name])=>name==='inspect_window'));
});

test('read-only window questions take one observation and leave mixed requests to the tool', () => {
  assert.deepEqual(summaryTarget('In window 321, where does this link go?'),{action:'observe',window_id:321});
  assert.deepEqual(summaryTarget('Describe window 321'),{action:'observe',window_id:321});
  for (const prompt of ['Inspect window 321 then press Save', 'In window 321, where is window 128?', 'Explain how to inspect window 321'])
    assert.equal(summaryTarget(prompt),undefined);
});

test('a label press revalidates the AX role, title and target without OCR', async () => {
  const f=fixture({health:inspectHealth,inspect_window:library,click_window:{ ...target,pointer:'agent',action:'AXPress',role:'AXLink' }});
  const r=await f.run('press 321 History');
  assert.equal(r.clicked,true);
  assert.deepEqual(f.calls.at(-1),['click_window',{...location,expected_role:'AXLink',expected_title:'History'}]);
  assert.equal(f.calls.some(([name])=>name==='capture'),false);
  for (const controls of [library.controls, [library.controls[0],library.controls[0]]]) {
    const g=fixture({health:inspectHealth,inspect_window:{...library,controls}});
    await assert.rejects(g.run(controls.length===3?'press 321 Reserve':'press 321 History'),/Disabled or ambiguous/);
    assert.ok(!g.calls.some(([path])=>path==='click_window' || path==='focus'));
  }
});

test('link selects only a guarded HTTPS destination and no coordinate fallback', async () => {
  const f=fixture({health:inspectHealth,click_window:{ ...target,pointer:'agent',action:'AXPress',role:'AXLink' }});
  await f.run('link 321 https://library.example/history');
  assert.deepEqual(f.calls.at(-1),['click_window',{...target,pointer:'agent',link_url:'https://library.example/history',expected_role:'AXLink'}]);
  await assert.rejects(fixture().run('link 321 https://library.example/history'),/guarded_links/);
  for (const url of ['file:///a','javascript:bad','https://user:pass@example.com','http://example.test','https://example.test bad']) {
    assert.throws(()=>parseCommand('open '+url));
    assert.throws(()=>parseCommand('link 321 '+url));
  }
  assert.deepEqual([...requestedURLs('Please read https://library.example.')],['https://library.example/']);
});

test('simple browser requests resolve a single explicit address before inference', () => {
  for (const prompt of ['Open https://library.example/catalog', 'Enter library.example/catalog into Safari',
    'In Safari, go to library.example/catalog.', 'Please visit https://library.example/catalog in Safari']) {
    const command = parseCommand('open https://library.example/catalog');
    assert.deepEqual(summaryTarget(prompt),command,prompt);
    assert.deepEqual([...requestedURLs(prompt)],[command.url],prompt);
  }
  for (const prompt of ['Open README.md', 'Do not open library.example in Safari',
    'In Safari, open http://library.example', 'Open https://user:pw@library.example in Safari',
    'Open file:///etc/hosts in Safari', 'Open library.example or other.example in Safari',
    'In Safari, open library.example then type something', 'Explain how to open library.example in Safari'])
    assert.equal(summaryTarget(prompt),undefined,prompt);
});

test('named profiles authorize only their canonical URL for the current request', () => {
  for (const prompt of ['Open the X profile @Cedar', 'List X articles and posts by @cedar',
      'Using screen control give me list of X active articles and post on @cedar account with summaries']) {
    const urls = requestedURLs(prompt);
    assert.deepEqual([...urls],['https://x.com/cedar']);
    for (const suffix of ['bank','/other','?next=example.com','#other']) assert.ok(!urls.has('https://x.com/cedar'+suffix));
  }
  for (const prompt of ['Do not open @cedar profile','Read @cedar or @cedarbank posts','Open @logout on X',
    'Show the X profile @cedar.invalid','Explain the phrase "open X profile @cedar"', 'Open it now'])
    assert.equal(requestedURLs(prompt).size,0,prompt);
});

test('icon-only controls survive the display limit and are separate from the browser search field', async () => {
  const controls = Array.from({length:64}, (_,n) => ({role:'AXButton',label:'Tool '+n,pressable:true}));
  controls[16] = {role:'AXTextField',label:'smart search field',editable:true,offset_x:376.5,offset_y:33.5};
  controls[28] = {role:'AXLink',label:'Search and explore',pressable:true,link:'https://library.example/explore',
    offset_x:30,offset_y:57};
  const f = fixture({health:inspectHealth,inspect_window:{...library,controls,partial:true}});
  const view = await f.run('observe 321');
  assert.equal(view.controls.length,28);
  assert.equal(view.partial,true);
  assert.ok(view.controls.some(r=>r.label==='Search and explore'));
  for (const command of ['inspect 321 search', 'inspect 321 magnifying glass', 'read 321 Search', 'read 321 🔍']) {
    const result = await f.run(command);
    assert.deepEqual(result.controls.map(row=>row.action),['editable','press'],command);
    if (command.startsWith('read')) assert.deepEqual(result.text,[]);
  }
  assert.match((await f.run('point 321 Search')).error,/exact control label/);
  assert.ok(!f.calls.some(([path])=>path==='click_window' || path==='focus'));
  const pointer = await f.run('point 321 Search and explore');
  assert.equal(pointer.clicked,false);
  assert.equal(pointer.role,'AXLink');
  assert.deepEqual(f.calls.at(-2),['focus',location]);
});

test('filtered reads avoid a second lookup on a text match and fail closed on stale AX results', async () => {
  const f=fixture({health:inspectHealth,inspect_window:{...library,window_id:555}});
  assert.equal((await f.run('read 321 Cedar')).count,1);
  assert.ok(!f.calls.some(([path])=>path==='inspect_window'));
  await assert.rejects(f.run('read 321 Search'),/target changed/);
  await assert.rejects(f.run('point 321 History'),/target changed/);
  assert.ok(!f.calls.some(([path])=>path==='focus'));
});

test('named control questions use a narrow AX query and keep OCR for missing controls', async () => {
  const request = summaryTarget('In window 321, where is the website’s magnifying glass icon for search?');
  assert.deepEqual(request,parseCommand('observe 321 magnifying glass'));
  const named = summaryTarget('In window 321, where is the History link?');
  assert.deepEqual(named,parseCommand('observe 321 History'));
  const f=fixture({health:inspectHealth,inspect_window:library});
  const result = await f.run('observe 321 History');
  assert.deepEqual(result.controls.map(row=>row.label),['History']);
  assert.ok(!f.calls.some(([path])=>path==='capture'));
  const unknown=await f.run('observe 321 Cedar');
  assert.deepEqual(unknown.controls,[]);
  assert.deepEqual(unknown.lines,['Cedar Harbor']);
  const legacy=await fixture().run('observe 321 History');
  assert.equal(legacy.controlsUnavailable,true);
  assert.deepEqual(legacy.lines,['Cedar Harbor']);
});

test('open verifies the URL before inspection and after capture, and reuses the correct page', async () => {
  const visited=[];
  const win={...browser,title:'Library'};
  const command=summaryTarget('Summarize https://library.example/');
  async function run(matches) {
    return macUI(command,async(path,body)=>{
      if (path==='health') return inspectHealth;
      if (path==='windows') return {windows:[win]};
      if (path==='windows?on_screen=false') return {windows:[win]};
      if (path==='inspect_window') {
        assert.equal(body.expected_url,library.page);
        assert.equal(body.pid,target.pid);
        return { ...library, matches_page: matches.shift() };
      }
      assert.equal(path,'capture');
      return { ...frame('Current exhibits'),title:win.title };
    },undefined, async url=>visited.push(url));
  }
  assert.equal((await run([true,true,true])).controls.length,3);
  assert.deepEqual(visited,[]);
  assert.deepEqual((await run([false,true,true,true])).lines,['Current exhibits']);
  assert.deepEqual(visited,[library.page]);
  await assert.rejects(run([true,false]),/before inspection/);
  await assert.rejects(run([true,true,false]),/during capture/);
  await assert.rejects(fixture().run('open https://library.example/'),/build 15/);
});

test('scoped Pi credentials never launch Safari, even through a profile helper', async () => {
  const scoped={ ...inspectHealth, scoped_access:true, scopes:['metadata','text'], guarded_links:true };
  const blocked=async path => {
    if (path==='health') return scoped;
    assert.ok(['windows','windows?on_screen=false'].includes(path),path);
    return { windows:[] };
  };
  for (const command of ['open https://library.example/', 'profile @cedar', 'posts @cedar', 'articles @cedar']) {
    await assert.rejects(macUI(parseCommand(command),blocked,undefined,
      async ()=>assert.fail('launch escaped the client grant')), {code:'scope_denied'});
  }
  const metadata=fixture({health:{...scoped, scopes:['metadata']}});
  await assert.rejects(metadata.run('read 321'),{code:'scope_denied'});
  assert.deepEqual(metadata.calls.map(([path])=>path),['health']);
  const result=await macUI(parseCommand('open https://library.example/'),async path=>{
    if (path==='health') return scoped;
    if (path==='windows') return {windows:[{...browser,title:'Library'}]};
    if (path==='inspect_window') return {...library,matches_page:true};
    assert.equal(path,'capture');
    return {...frame('Current exhibits'),title:'Library'};
  },undefined,async ()=>assert.fail('opened a visible page'));
  assert.deepEqual(result.lines,['Current exhibits']);
});

test('queued navigation verifies the receipt and never retries a lost acknowledgement locally', async () => {
  for (const mode of ['accepted','missing','rejected']) {
    let launched=false;
    const pending=macUI(parseCommand('open https://library.example/'),async (path,body)=>{
      if (path==='health') return {...inspectHealth, scoped_access:false, background_navigation:true};
      if (path==='windows' || path==='windows?on_screen=false')
        return {windows:launched ? [{...browser,title:'Library'}] : []};
      if (path==='open_url') {
        assert.equal(launched,false);
        assert.equal(body.url,library.page);
        assert.match(body.request_id,/^[a-f0-9-]{36}$/);
        launched=true;
        if (mode==='rejected') throw new Error('Revoked');
        return {action:'requested',request_id: mode==='missing' ? undefined : body.request_id.toUpperCase()};
      }
      if (path==='inspect_window') return {...library,matches_page:true};
      assert.equal(path,'capture');
      return {...frame('Current exhibits'),title:'Library'};
    },undefined,async ()=>assert.fail('uncoordinated launch'));
    if (mode==='accepted') assert.deepEqual((await pending).lines,['Current exhibits']);
    else await assert.rejects(pending,mode==='missing' ? /not confirmed/ : /Revoked/);
    assert.equal(launched,true);
  }
});
