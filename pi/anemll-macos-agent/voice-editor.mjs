// Explicit, session-only Pi draft receiver. No shell input, prompt submission,
// clipboard, HTTP port, transcript storage or model call.
import { createServer } from 'node:net';
import { randomBytes } from 'node:crypto';
import { chmodSync, lstatSync, mkdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, basename } from 'node:path';

export function insertDraft(ctx, text) {
  if (typeof text !== 'string' || !text.trim() || Buffer.byteLength(text) > 2048 ||
      /[\x00-\x1f\x7f-\x9f\u2028\u2029]/u.test(text)) return 'invalid';
  if (!ctx.isIdle()) return 'busy';
  if (ctx.ui.getEditorText() !== '') return 'draft';
  ctx.ui.setEditorText(text);
  if (ctx.ui.getEditorText() !== text) return 'unconfirmed';
  // Pi's setEditorText alone does not request a redraw on an idle TUI.
  ctx.ui.setStatus('mac-voice','Voice draft · Enter to send');
  return 'ok';
}

export async function voiceEditor(ctx, home = homedir()) {
  const directory = join(home,'.pi','agent','voice');
  mkdirSync(directory,{mode:0o700,recursive:true});
  const info = lstatSync(directory);
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o077))
    throw new Error('Pi voice requires a private ~/.pi/agent/voice directory.');
  const id = randomBytes(8).toString('hex');
  const path = join(directory,id+'.sock');
  if (Buffer.byteLength(path) >= 104) throw new Error('Pi voice socket path is too long.');
  let active = true;
  const server = createServer({allowHalfOpen:true}, socket => {
    socket.setTimeout(1500,()=>socket.destroy());
    socket.on('error',()=>socket.destroy());
    let raw = '';
    socket.setEncoding('utf8');
    socket.on('data',chunk => {
      raw += chunk;
      if (Buffer.byteLength(raw)>8192) socket.destroy();
    });
    socket.on('end',()=>{
      if (!active || socket.destroyed) return socket.destroy();
      try { socket.end(insertDraft(ctx,JSON.parse(raw))); }
      catch { socket.end('invalid'); }
    });
  });
  server.maxConnections = 2;
  await new Promise((resolve,reject)=>{
    server.once('error',reject);
    server.listen(path,resolve);
  });
  server.unref();
  const initialTitle = 'pi - '+basename(ctx.cwd);
  try {
    chmodSync(path,0o600);
    // The host checks the frontmost terminal title at both ends of a command.
    ctx.ui.setTitle('CC-'+id+' | '+initialTitle);
    ctx.ui.setStatus('mac-voice','Voice drafts on');
  } catch (error) {
    server.close();
    throw error;
  }
  return {path, close() {
    if (!active) return;
    active=false;
    server.close();
    ctx.ui.setStatus('mac-voice',undefined);
    ctx.ui.setTitle(initialTitle);
  }};
}
