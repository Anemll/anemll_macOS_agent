import { test } from 'node:test';
import assert from 'node:assert/strict';
import { insertDraft } from '../pi/anemll-macos-agent/voice-editor.mjs';

test('Pi voice edits only idle, empty editors and never submits a command', () => {
  let text = '', idle = false, writes = 0;
  const ctx = {isIdle:()=>idle,ui:{
    setEditorText(value){text=value;writes++},
    getEditorText(){return text},
    setStatus(){},
  }};
  assert.equal(insertDraft(ctx,'status'),'busy');
  idle=true;
  for (const value of ['','   ',null,'status\r','status\n','\x1b[A','a'.repeat(2049),'a\u2028b'])
    assert.equal(insertDraft(ctx,value),'invalid');
  assert.equal(writes,0);
  assert.equal(insertDraft(ctx,'look over these changes'),'ok');
  assert.equal(insertDraft(ctx,'replace this'),'draft');
  assert.equal(text,'look over these changes');
  assert.equal(writes,1);
});
