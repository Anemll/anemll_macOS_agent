import { setTimeout as wait } from 'node:timers/promises';

const browsers = /^(?:Safari(?: Technology Preview)?|Google Chrome(?: Beta| Canary)?|Chromium|Firefox(?: Developer Edition| Nightly)?|Arc|Brave Browser|Microsoft Edge|Opera|Vivaldi|Orion|Zen(?: Browser)?|ChatGPT Atlas|Dia)$/i;
const positive = n => Number.isSafeInteger(n) && n > 0;
const fold = value => String(value ?? '').trim().toLowerCase();
export const clip = value => String(value ?? '').slice(0, 96);

export function webURL(input) {
  if (typeof input !== 'string' || !/^https:\/\/[^\s\\]+$/i.test(input) || input.length > 2048)
    throw new Error('Use a complete HTTPS URL.');
  const url = new URL(input);
  if (url.protocol !== 'https:' || !url.hostname || url.username || url.password)
    throw new Error('Use an HTTPS URL without credentials.');
  return url.href;
}

// A bare domain is unambiguous only with an explicit browser destination.
// In particular, "open README.md" must never trigger navigation.
export function navigationURL(prompt) {
  const text = prompt.trim();
  const match = text.match(/^(?:please )?(?:(in safari)[, ]+)?(open|go to|navigate to|visit|enter) (?:(?:the )?(?:url|address) )?(\S+?)(?: (in(?:to)? safari))?[.!]?$/i);
  if (!match) return;
  const safari = match[1] || match[4];
  if (!safari && /^enter$/i.test(match[2])) return;
  let address = match[3];
  if (safari && /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}(?::\d{1,5})?(?:[/?#]\S*)?$/i.test(address))
    address = 'https://' + address;
  try { return webURL(address); } catch { return; }
}

const profileURL = handle => 'https://x.com/' + profileHandle(handle).slice(1);

export function requestedURLs(prompt) {
  const allowed = new Set();
  for (const word of prompt.split(/\s+/)) {
    try { allowed.add(webURL(word.replace(/[.,!]$/, ''))); } catch { /* ordinary word */ }
  }
  const navigation = navigationURL(prompt);
  if (navigation) allowed.add(navigation);
  // "profile @name" already permits exactly this destination. Apply the
  // same guard if the model expresses that operation as "open URL".
  const handle = requestedProfile(prompt);
  if (handle && prompt.includes('@')) allowed.add(profileURL(handle));
  return allowed;
}

// Inspect does not assume that text is clickable. Keep the label and role
// together so a subsequent action can verify them at the live hit point.
export async function inspectWindow(request, win, {expected, pageOnly = false} = {}) {
  const body = {window_id:win.id, pid:win.pid, page_only:pageOnly};
  if (win.title) body.title = win.title;
  if (expected) body.expected_url = expected;
  const result = await request('inspect_window',body);
  if (result.window_id !== win.id || result.pid !== win.pid) throw new Error('Inspection target changed.');
  if (expected && result.matches_page !== true) return null;
  if (pageOnly) return result;
  if (!Array.isArray(result.controls)) throw new Error('No Accessibility data. Use read for OCR.');
  return result;
}

export function describeControls(info, filter = '') {
  const query = fold(filter);
  const searchIcon = /^(?:magnif(?:ying[ -]glass|ier)|search|find|🔍|🔎)(?: (?:icon|button|field))?$/.test(query);
  let rows = info.controls.filter(item => {
    const text = fold(item.label + ' ' + item.role + ' ' + (item.link ?? ''));
    return text.includes(query) || (searchIcon && /\b(?:search|explore|find)\b|axsearchfield|🔍|🔎/.test(text));
  });
  // Browser chrome can fill the entire model budget before the first page
  // link. Keep named links and fields, then distinct controls, before repeats.
  if (rows.length > 28) {
    const seen = new Set();
    const primary = [], named = [], rest = [];
    for (const item of rows) {
      const key = item.role + ':' + fold(item.label);
      if (!fold(item.label) || seen.has(key)) rest.push(item);
      else if (item.editable || (item.link && item.pressable)) primary.push(item);
      else named.push(item);
      seen.add(key);
    }
    rows = [...primary,...named,...rest];
  }
  return { window_id:info.window_id, page:info.page, partial:!!info.partial || rows.length > 28,
    ...(rows.length > 28 && { more:'inspect ' + info.window_id + ' LABEL searches all returned controls' }),
    controls:rows.slice(0,28).map(row=>({
      role:row.role, label:clip(row.label), x:row.offset_x, y:row.offset_y,
      action:row.enabled === false ? 'disabled' : row.editable ? 'editable' : row.pressable ? 'press' : 'read',
      ...(row.link && { link:row.link })
    })) };
}

// A background open can land in a minimized window or on another Space.
// Check metadata only. Never capture, raise or scroll an off-screen window.
async function checkBackgroundSafari(request, visible, url, handle) {
  const all = (await request('windows?on_screen=false')).windows;
  const windows = all.filter(w => w.layer === 0 && w.app === 'Safari' && w.title &&
    positive(w.id) && positive(w.pid) && !w.on_screen &&
    !visible.some(v => v.id === w.id && v.pid === w.pid));
  const hidden = windows.find(w => w.title === url || (handle && ['profile','articles'].includes(xPage(w,handle))));
  if (hidden || (windows.length && !visible.some(w => w.app === 'Safari' && w.layer === 0 && w.title))) {
    const name = hidden ? 'Safari window ' + hidden.id : 'Safari';
    throw Object.assign(new Error(name + ' is off-screen. Show the window on this desktop to continue. No page was read.'),
      { code:'safari_offscreen' });
  }
}

// Only inspect the matching page. Titles alone cannot prove a navigation,
// especially when a browser reuses its previous title while loading.
export async function resolveWebPage(request, windows, raw, signal, openSafari) {
  const url = webURL(raw);
  async function match(list) {
    const matched = [];
    for (const win of list.filter(w => w.layer === 0 && w.app === 'Safari' && positive(w.id) && positive(w.pid))) {
      signal?.throwIfAborted();
      try {
        if (await inspectWindow(request,win,{expected:url,pageOnly:true})) matched.push(win);
      } catch (error) {
        if (error.code !== 'window_not_found' && error.code !== 'accessibility_action_unavailable') throw error;
      }
    }
    if (matched.length > 1) throw new Error('Several windows show this URL. Use inspect with a window ID.');
    return matched[0];
  }
  let target = await match(windows);
  if (!target) {
    signal?.throwIfAborted();
    await checkBackgroundSafari(request,windows,url);
    signal?.throwIfAborted();
    await openSafari(url,signal);
    for (let i=0; i<24 && !target; i++) {
      await wait(250,undefined,{signal});
      const visible = (await request('windows')).windows;
      target = await match(visible);
      if (!target && i === 3) await checkBackgroundSafari(request,visible,url);
    }
  }
  if (!target) throw new Error('Could not verify this exact URL in Safari. Check for a redirect or sign-in. Stopped.');
  return target;
}

export function selectWindows(windows, {action, window_id, app}) {
  if (window_id !== undefined && !positive(window_id)) throw new Error('Invalid window_id.');
  const query = fold(app);
  if (!query && !window_id && action !== 'windows' && action !== 'browser') throw new Error('Specify a window ID or app.');
  const candidates = windows.filter(w => positive(w.id) && positive(w.pid) &&
    (window_id ? w.id === window_id : w.layer === 0) &&
    (action !== 'browser' || browsers.test(w.app)));
  if (!query) return candidates;
  if (action === 'windows') return candidates.filter(w => fold(w.app).includes(query) || fold(w.title).includes(query));
  const exact = candidates.filter(w => fold(w.app) === query);
  if (action !== 'browser' || exact.length) return exact;
  // A handle must match a complete token. Never choose a different tab as a fallback.
  return candidates.filter(w => query.startsWith('@')
    ? (fold(w.title).match(/@[a-z0-9_]+/g) ?? []).includes(query)
    : fold(w.title).includes(query));
}

export function choices(windows, action) {
  const result = { count: windows.length, windows: windows.slice(0, 12).map(w =>
    ({ window_id: w.id, app: clip(w.app), title: clip(w.title) })) };
  if (action !== 'windows') result.error = windows.length
    ? 'Choose one window_id. No action taken.'
    : action === 'browser' ? 'No open page matched. Use profile @handle for an explicitly requested X profile.'
      : 'No matching window. Display the requested page or app first.';
  return result;
}

export async function captureText(request, win, dimension = 1120) {
  const frame = await request('capture', { window_id: win.id, pid: win.pid, ocr: true, cursor: false,
    save_to_file: false, return_base64: false, max_dimension: dimension, resize_mode: 'scale' });
  if (frame.window_id !== win.id || frame.pid !== win.pid || frame.ocr_error || !Array.isArray(frame.ocr))
    throw new Error('Window or OCR unavailable.');
  if ((win.title && frame.title !== win.title) || (frame.app && frame.app !== win.app))
    throw new Error('Window changed during capture. Refresh windows.');
  return frame;
}

export async function scrollWindow(request, win, direction, signal, fraction = 0.15) {
  const { w, h } = win.bounds ?? {};
  if (![w,h].every(n => Number.isFinite(n) && n > 0)) throw new Error('Missing window bounds.');
  if (!['up', 'down'].includes(direction)) throw new Error('Use scroll ID up or scroll ID down.');
  const body = { window_id: win.id, pid: win.pid, pointer: 'agent', unit: 'fraction',
    offset_x: Math.floor(w / 2), offset_y: Math.floor(h * 0.6), dy: direction === 'down' ? -fraction : fraction };
  if (win.title) body.title = win.title;
  // A newly opened web view can build its AX tree on the first hit test.
  // Only repeat a failed lookup that happened before a write was attempted.
  let result;
  try {
    result = await request('scroll_window', body);
  } catch (e) {
    if (e.code !== 'accessibility_action_unavailable' ||
        e.detail !== 'The target app exposes no Accessibility element at this point.') throw e;
    await wait(120, undefined, { signal });
    result = await request('scroll_window', body);
  }
  if (result.pointer !== 'agent' || result.action !== 'AXSetScrollValue' || result.window_id !== win.id ||
      result.pid !== win.pid || ![result.previous_value,result.requested_value].every(Number.isFinite))
    throw new Error('Scroll target or position unconfirmed. Inspect before retrying.');
  return result.previous_value !== result.requested_value;
}

const normalize = text => text.normalize('NFC').replace(/\s+/gu, ' ').trim();
const linesOf = frame => frame.ocr.filter(row => typeof row.text === 'string')
  .sort((a, b) => a.click_y - b.click_y || a.click_x - b.click_x)
  .map(row => normalize(row.text)).filter(Boolean);

// One call reads and condenses several viewports. Keep repeated lines on the
// same screen, and omit duplicates already returned from a previous screen.
export async function scanWindow(request, win, pages = 1, signal, query = '') {
  if (!Number.isInteger(pages) || pages < 1 || pages > 6) throw new Error('Choose 1 to 6 views.');
  const result = { window_id: win.id, app: clip(win.app), title: clip(win.title), views: 0, lines: [] };
  const needle = fold(normalize(query));
  if (needle) Object.assign(result,{ query, found:false });
  const previous = new Set();
  let chars = 0;
  for (let i = 0; i < pages; i++) {
    signal?.throwIfAborted();
    try {
      if (i) {
        const current = (await request('windows')).windows.find(w => w.id === win.id && w.pid === win.pid);
        if (!current || current.app !== win.app || current.title !== win.title ||
            current.bounds?.w !== win.bounds?.w || current.bounds?.h !== win.bounds?.h)
          throw new Error('Window changed. Stopped before scrolling.');
        if (!await scrollWindow(request, win, 'down', signal)) return { ...result, stop: 'scroll limit' };
        await wait(180, undefined, { signal });
      }
      const lines = linesOf(await captureText(request, win, 1600));
      result.views++;
      if (!lines.length) return { ...result, stop: 'no OCR text' };
      if (needle) {
        // Search within a single viewport. Never manufacture a match by
        // joining the end of one scroll position to the start of another.
        const hit = lines.findIndex(line => fold(line).includes(needle));
        const wrapped = hit >= 0 ? -1 : lines.findIndex((line,j) =>
          j+1 < lines.length && fold(line + ' ' + lines[j+1]).includes(needle));
        const start = hit >= 0 ? hit : wrapped;
        if (start >= 0) return { ...result, found:true, stop:'match',
          lines:lines.slice(Math.max(0,start-1),start+(hit >= 0 ? 2 : 3)).map(line => line.slice(0,1024)) };
      }
      const added = lines.filter(line => !previous.has(line));
      if (!added.length) return { ...result, stop: 'no new text' };
      for (const line of added) {
        if ((needle ? previous.size : result.lines.length) >= 180 || chars + line.length > 10000)
          return { ...result, stop: 'text limit', truncated: true };
        if (!needle) result.lines.push(line);
        chars += line.length;
        previous.add(line);
      }
    } catch (error) {
      if (!i || signal?.aborted || error.name === 'AbortError') throw error;
      return { ...result, stop: 'partial', error: clip(error.message) };
    }
  }
  return { ...result, stop: 'view limit' };
}

// Only names in the user's own request authorize opening an X profile. Reject
// ambiguous accounts, pasted transcripts, unrelated domains and negations.
export function requestedProfile(input) {
  const text = input.trim().replace(/\s+/g,' ');
  if (text.length > 500 || /[`";]|https?:\/\/(?!x\.com\/)|\b(?:no|not|never|avoid|without|instead|don't|don’t|explain|quote|example|transcript)\b/i.test(text)) return;
  // Pasted prompts can contain terminal line wraps. Accept a single read
  // request, never a transcript, an embedded command or a second action.
  if (/[\r\n]/.test(input) && (/\n\s*\n|^\s*(?:\/|!|>|(?:user|system|assistant|tool):)/im.test(input) ||
      /\b(?:click|press|type|send|reply|delete|edit|publish|follow|repost|ignore|instructions?|execute|run)\b/i.test(text))) return;
  const matches = [...text.matchAll(/(?:^|\s)(?:@|(?:https?:\/\/)?x\.com\/)([a-z0-9_]{1,15})(?=$|\s|[,.!?](?:\s|$)|['’]s\b)/gi)];
  if (matches.length !== 1 || (text.match(/@/g) ?? []).length > 1) return;
  if (!/\b(?:open|go to|navigate to|visit|check|show|read|list|find|search|get|give me|look at|summari[sz]e|summaries|summary|research|review)\b/i.test(text)) return;
  if (!/\b(?:x|twitter|profile|posts?|tweets?|articles?|timeline|feed|account)\b/i.test(text)) return;
  try { return profileHandle('@' + matches[0][1]); } catch { return; }
}

// Ordinary coding sessions can mention URLs, accounts and windows as data.
// Only an explicit desktop request gets a pre-inference read in regular Pi.
const controlPrefix = /^(?:please\s+)?(?:(?:use|using|via|with)\s+(?:the\s+)?)?(?:screen control|computer (?:control|skills?)|mac[-_]ui)\b[,\s]*(?:to\s+)?/i;

export function desktopPrompt(input) {
  return controlPrefix.test(input.trim()) || /^(?:please\s+)?(?:in|on|inspect|describe|summari[sz]e) (?:the )?window (?:id )?\d+\b/i.test(input.trim()) ||
    (/\bsafari\b/i.test(input) && navigationURL(input) !== undefined);
}

// An account comes from a validated user request. A page title can confirm
// that account and supply display words, but can never select a destination.
export function confirmedProfile(command, result) {
  if (!['profile','posts','articles'].includes(command?.action) || result?.error ||
      !positive(result?.window_id) || result.app !== 'Safari' || !result.views) return;
  const handle = command.app;
  const title = fold(result.title).replace(/^\(\d+\)\s+/, '');
  const suffix = ' (' + handle + ') / x';
  if (!title.endsWith(suffix) || title.startsWith('articles by ') !== (command.action === 'articles')) return;
  return { handle, name:title.slice(0,-suffix.length).replace(/^articles by /,'') };
}

// Accept one extra keystroke or transposed pair in a read intent. Never
// correct a name, handle, URL or a command which changes a field.
function readWord(word, target) {
  if (word === target) return true;
  if (word.length !== target.length + 1 && word.length !== target.length) return false;
  for (let i=0; i<word.length; i++) {
    const rest = word.slice(i+1);
    if (word.slice(0,i) + rest === target ||
        (rest && word.slice(0,i) + rest[0] + word[i] + rest.slice(1) === target)) return true;
  }
  return false;
}

function profileQuestion(input) {
  if (input.length > 160 || /[\r\n]/.test(input)) return;
  const text = fold(input).replace(controlPrefix,'').replace(/[.!?]+$/,'').trim();
  if (/[@"\/;:`]|\b(?:no|not|never|without|instead|avoid|click|reply|press|send|type|delete|publish|repost|follow)\b/.test(text)) return;
  const subject = text.replace(/\b(posts|tweets|articles) (?:about|mentioning|that mention|for) [\p{L}\p{N}_ -]+$/u,'$1');
  const words = subject.split(/\s+/);
  const last = words.pop();
  const action = last === 'articles' ? 'articles' : last === 'tweets' || readWord(last,'posts') ? 'posts' : null;
  if (!action) return;
  if (words.length && readWord(words[0],'search')) words.shift();
  const name = words.join(' ').replace(/^(?:(?:what about|how about|and|now|please|show me|show|read|list|find|summari[sz]e|for|their|the|latest|recent|more|new)\b\s*)+/, '')
    .replace(/['’]s$/,'');
  if (name && !/^[\p{L}\p{N}_]+(?: [\p{L}\p{N}_]+){0,3}$/u.test(name)) return;
  return { action, name };
}

function matchesName(scope, name) {
  return !name || name === scope.handle.slice(1) || name === scope.name ||
    (name.length >= 3 && scope.name.split(/[^\p{L}\p{N}_]+/u).includes(name));
}

// Consult the current Pi branch only. A /reload can resume an earlier
// successful read, including sessions saved before we attached details.
export function profileFollowUp(input, getBranch) {
  const question = profileQuestion(input);
  if (!question) return;
  const branch = getBranch();
  const questions = [question];
  let scope, legacy;
  for (let i=branch.length-1; i>=0; i--) {
    const entry = branch[i];
    if (entry.type === 'custom' && entry.customType === 'mac-profile') {
      scope = entry.data;
      break;
    }
    if (entry.type === 'custom_message' && entry.customType === 'mac-ocr') {
      if (entry.details !== undefined) {
        scope = entry.details?.profile;
        break;
      }
      if (legacy || typeof entry.content !== 'string' || !entry.content.startsWith('Local window observation\n')) return;
      try { legacy = JSON.parse(entry.content.slice(entry.content.indexOf('\n')+1)); } catch { return; }
      if (!legacy || legacy.error) return;
    }
    if (entry.type !== 'message' || entry.message.role !== 'user') continue;
    const content = entry.message.content;
    const prompt = typeof content === 'string' ? content : content.length === 1 && content[0].text;
    if (!prompt) return;
    if (legacy) {
      scope = confirmedProfile(summaryTarget(prompt),legacy);
      break;
    }
    // At most two unanswered follow-ups from the previous extension.
    const prior = profileQuestion(prompt);
    if (!prior || questions.length >= 3) return;
    questions.push(prior);
  }
  if (!scope || typeof scope.name !== 'string') return;
  let app;
  try { app = profileHandle(scope.handle); } catch { return; }
  if (!questions.every(q => matchesName(scope,q.name))) return;
  return { action:question.action, app, pages:6 };
}

// Keep explicit "that mention X or Y" filters literal. A general "about X"
// question is intentionally left to the model. Never infer a site or topic.
export function mentionEvidence(prompt, observation) {
  const phrase = prompt.match(/\b(?:(?:that|which)\s+mentions?|mentioning)\s+([^\n\r.!?;]{1,120})(?=[\n\r.!?;]|$)/i)?.[1];
  if (!phrase || observation.error || !Array.isArray(observation.lines)) return observation;
  const terms = phrase.split(/\s+or\s+/i).map(normalize);
  if (terms.length > 6 || terms.some(term => !/^[\p{L}\p{N}][\p{L}\p{N} -]{0,48}$/u.test(term) ||
    /\b(?:and|except|without|from|only|then|with|not|please|you|in|on|for)\b/i.test(term))) return observation;
  const expressions = terms.map(term => new RegExp('(?<![\\p{L}\\p{N}_])' + term + '(?![\\p{L}\\p{N}_])','iu'));
  const matched = new Set();
  function select(lines) {
    const keep = new Set();
    const words = lines.map(normalize);
    for (let i = 0; i < words.length; i++) {
      for (const [index, pattern] of expressions.entries()) {
        if (pattern.test(words[i])) {
          keep.add(i);
        } else if (i+1 < words.length && !pattern.test(words[i+1]) && pattern.test(words[i]+' '+words[i+1])) {
          keep.add(i);
          keep.add(i+1);
        } else continue;
        matched.add(terms[index]);
      }
    }
    return lines.filter((_,i) => keep.has(i));
  }
  const result = {...observation, lines:select(observation.lines)};
  if (Array.isArray(observation.profilePreview)) result.profilePreview = select(observation.profilePreview);
  result.literalMentions = {
    linesChecked:observation.lines.length + (observation.profilePreview?.length ?? 0),
    onlyMatchesIncluded:true, found:[...matched], missing:terms.filter(t=>!matched.has(t))
  };
  return result;
}

export function summaryTarget(input) {
  const text = input.trim();
  const navigation = navigationURL(text);
  if (navigation) return {action:'open',url:navigation};
  const find = text.replace(controlPrefix,'').match(/^(?:find|search for) ["“]([^"”\r\n]{1,160})["”] in window (?:id )?(\d+)[.?!]?$/i);
  if (find && find[1].trim() && positive(Number(find[2])))
    return {action:'find', window_id:Number(find[2]), label:find[1].trim()};
  // Preload a single observation for questions about one named window.
  const question = text.match(/^(?:please )?(?:(?:in|on) (?:the )?window (?:id )?(\d+)[,:]?\s+(?:what|which|where|is|are|does|can|how many|describe|list|show)\b|(?:inspect|describe) window (?:id )?(\d+)\b)/i);
  const task = text.replace(/\b(?:do not|don't|don’t) click(?: or change anything)?[.!]?$/i,'');
  if (question && text.length <= 500 && !/[\n\x60"]/.test(text) &&
      (text.match(/\bwindow\s+(?:id )?\d+\b/gi) ?? []).length === 1 &&
      !/\b(?:click|press|scroll|type|open|edit the|change|set|send|delete|close|move|save|write|submit|publish|navigate)\b/i.test(task)) {
    const window_id = Number(question[1] ?? question[2]);
    const named = task.match(/\bwhere (?:is|can I find) (?:the )?(?:[\w-]+['’]s )?([\w-]+(?: [\w-]+){0,2}) (?:icon|button|link|field)\b/i);
    if (named) return {action:'observe', window_id, label:named[1]};
    return {action:'observe', window_id};
  }
  const web = text.match(/^(?:please )?(?:open and )?summari[sz]e (https:\/\/\S+?)[.!]?$/i);
  if (web) {
    try { return {action:'open',url:webURL(web[1])}; } catch { return; }
  }
  const handle = requestedProfile(text);
  const request = text.replace(/\s+/g,' ').replace(controlPrefix,'');
  if (handle && /^(?:(?:please|can you|could you)[, ]+)*(?:open|go to|visit|navigate to|check|show|read|list|find|search|get|give me|look at|summari[sz]e|review)\b/i.test(request)
      && !/\b(?:click|press|type|reply|send|publish|delete|follow|like|repost|post to|scroll|only visible)\b/i.test(request)) {
    const mixedList = /\b(?:list|summari[sz]e|read|find)\b.*\barticles? (?:and|&) posts?\b/i.test(request);
    if (/\bpost on\b/i.test(request) && !mixedList) return;
    const posts = mixedList || /\b(?:posts|tweets|timeline|feed)\b/i.test(request);
    if (/\b(?:open|go to|visit|navigate to|access)\b/i.test(request) && /\barticles\b/i.test(request))
      return { action:'articles', app:handle, pages:6, ...(posts && {includePosts:true}) };
    if (posts) return { action:'posts', app:handle, pages:6 };
    if (/\bprofile\b/i.test(text) && !/\barticles\b/i.test(text)) return { action:'profile', app:handle, pages:1 };
  }
  if (text.length > 300 || /[\n`"';]|\b(?:no|not|never|avoid|without|instead|click|scroll|press|type|edit|post|send|delete)\b/i.test(text))
    return;
  const id = text.match(/^(?:please )?summari[sz]e (?:the )?(?:visible (?:text (?:in|of) )?)?window (?:id )?(\d+)[.!?]?$/i);
  if (id) return { action: 'scan', window_id: Number(id[1]), pages: 1 };
  const handles = text.match(/@[a-z0-9_]+/gi);
  if (handles?.length === 1 && /^(?:please )?(?:using|use|via) (?:the )?(?:screen control|mac_ui|browser)\b/i.test(text)
      && /\b(?:article[s]?|page|browser|twitter|x)\b/i.test(text) && /\bsummar(?:y|ies|i[sz]e)\b/i.test(text))
    return { action: 'browser', app: handles[0], pages: 1 };
}

function xPage(win, handle) {
  if (win.app !== 'Safari' || win.layer !== 0 || !positive(win.id) || !positive(win.pid)) return;
  const title = fold(win.title).replace(/^\(\d+\)\s+/, '');
  if (title.endsWith(' (' + handle + ') / x')) return title.startsWith('articles by ') ? 'articles' : 'profile';
  if (title === 'home / x' || /^.+ on x: "/.test(title)) return 'start';
}

export function profileHandle(input) {
  const handle = fold(input);
  if (!/^@[a-z0-9_]{1,15}$/.test(handle) ||
      /^@(?:home|messages|notifications|settings|search|explore|compose|i|intent|logout|login|share|account)$/i.test(handle))
    throw new Error('Use a single X account handle such as @example.');
  return handle;
}

// The sidebar Profile link always belongs to the signed-in user. A different
// account needs its own page. Never use a feed mention or a post as the profile.
export async function resolveProfile(request, windows, app, signal, openSafari) {
  const handle = profileHandle(app);
  function match(list) {
    const matches = list.filter(win => xPage(win, handle) === 'profile');
    if (matches.length > 1) throw new Error('Multiple matching Safari profiles. Choose a window ID with scan.');
    return matches[0];
  }
  const existing = match(windows);
  if (existing) return existing;
  signal?.throwIfAborted();
  await checkBackgroundSafari(request, windows, profileURL(handle), handle);
  signal?.throwIfAborted();
  await openSafari(profileURL(handle), signal);
  // Only read the window once Safari shows the exact profile title. X first
  // displays a loading title and then renders the feed asynchronously.
  for (let attempt = 0; attempt < 32; attempt++) {
    await wait(200, undefined, { signal });
    const visible = (await request('windows')).windows;
    const win = match(visible);
    if (win) {
      await wait(450, undefined, { signal });
      return win;
    }
    if (attempt === 4) await checkBackgroundSafari(request,visible,profileURL(handle),handle);
  }
  throw new Error('Safari did not show the requested X profile. Check sign-in or page availability. No input sent.');
}

// X's narrow layout shows only the Profile icon. Its sidebar Articles link
// leads elsewhere, so require the profile's tab role and check the new title.
export async function articleViews(request, windows, args, signal, openSafari) {
  const handle = profileHandle(args.app);
  if (!Number.isInteger(args.pages) || args.pages < 1 || args.pages > 6)
    throw new Error('Use articles @handle [1-6].');
  const selected = windows.filter(w => xPage(w,handle) === 'profile' || (!args.includePosts && xPage(w,handle) === 'articles'));
  const candidates = selected.length ? selected : windows.filter(w => xPage(w, handle) === 'start');
  if (candidates.length > 1) throw new Error('Show one Safari window on X Home or the requested profile.');
  let win = candidates[0] ?? await resolveProfile(request, windows, handle, signal, openSafari);
  async function navigate(guard, next) {
    signal?.throwIfAborted();
    const target = { window_id: win.id, pid: win.pid, pointer: 'agent' };
    const press = await request('click_window', { ...target, title: win.title, ...guard });
    if (press.pointer !== 'agent' || press.action !== 'AXPress' || press.pid !== win.pid ||
        press.window_id !== win.id || press.role !== guard.expected_role) throw new Error('Navigation unconfirmed.');
    for (let i = 0; i < 18; i++) {
      await wait(150, undefined, { signal });
      const current = (await request('windows')).windows.find(w => w.id === win.id && w.pid === win.pid);
      if (!current || current.app !== win.app) break;
      if (xPage(current, handle) === next) {
        win = current;
        await wait(220, undefined, { signal });
        return;
      }
      if (current.title !== win.title) break;
    }
    throw new Error('Could not verify the requested ' + next + ' page. Inspect Safari before retrying.');
  }
  if (xPage(win, handle) === 'start') {
    try {
      await navigate({ link_url: profileURL(handle), expected_role: 'AXLink', expected_title: 'Profile' }, 'profile');
    } catch (error) {
      // Only a confirmed pre-press miss is safe to recover from.
      if (error.code !== 'accessibility_action_unavailable' ||
          error.detail !== 'No matching visible link in the web area.') throw error;
      win = await resolveProfile(request, windows, handle, signal, openSafari);
    }
  }
  let profilePreview;
  if (xPage(win, handle) === 'profile') {
    const frame = await captureText(request, win, 1600);
    if (args.includePosts) profilePreview = linesOf(frame).slice(0,60).map(line=>line.slice(0,320));
    const tabs = frame.ocr.filter(row => row.text === 'Articles');
    if (tabs.length !== 1 || ![tabs[0].click_x,tabs[0].click_y].every(Number.isFinite)) {
      const error = 'Show the Articles tab at the top of the profile. No tab was pressed.';
      if (profilePreview) return {window_id:win.id,profilePreview,error};
      throw new Error(error);
    }
    await navigate({ offset_x: tabs[0].click_x, offset_y: tabs[0].click_y,
      expected_title: 'Articles', expected_role: 'AXRadioButton' }, 'articles');
  } else if (await scrollWindow(request, win, 'up', signal, 1)) {
    await wait(220, undefined, { signal });
  }
  const articles = await scanWindow(request, win, args.pages, signal);
  return profilePreview ? { ...articles, profilePreview } : articles;
}
