import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promptHistory } from '../pi/anemll-macos-agent/prompt-history.mjs';

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'pi-mac-test-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const warnings = [];
  const open = () => promptHistory(dir, message => warnings.push(message));
  return { open, warnings, file: join(dir, 'pi-mac', 'prompts.json') };
}

test('reload prompts and slash commands in editor order across terminals', t => {
  const { open, warnings, file } = fixture(t);
  const first = open(), second = open();
  assert.deepEqual(first.load(), []);
  first.remember('Describe this window\nin two sentences');
  second.remember('/mac windows');
  first.remember('/mac inspect 123');
  second.remember('/mac windows');
  assert.deepEqual(open().load(), [
    'Describe this window\nin two sentences', '/mac inspect 123', '/mac windows'
  ]);
  assert.equal(statSync(file).mode & 0o777, 0o600);
  assert.deepEqual(warnings, []);
});

test('omit sensitive commands and credentials from the on-disk prompts', t => {
  const { open, file } = fixture(t);
  const old = process.env.ANEMLL_TOKEN;
  process.env.ANEMLL_TOKEN = 'example-host-key';
  t.after(() => {
    if (old === undefined) delete process.env.ANEMLL_TOKEN;
    else process.env.ANEMLL_TOKEN = old;
  });
  const history = open();
  for (const input of [
    '/mac observe 321', 'hello example-host-key', '00000000-aaaa-bbbb-cccc-123456789abc',
    '  /mac   set 123 Old => New', 'token=example', 'Authorization: Bearer example',
    '!echo example', '/login example', '\x1b[1A', 'x'.repeat(8193), ' '
  ]) history.remember(input);
  assert.deepEqual(JSON.parse(readFileSync(file, 'utf8')), ['/mac observe 321']);
});

test('keep only the latest 100 distinct prompts', t => {
  const { open } = fixture(t);
  const history = open();
  for (let n = 1; n <= 103; n++) history.remember('Question ' + n);
  const items = open().load();
  assert.equal(items.length, 100);
  assert.equal(items[0], 'Question 4');
  assert.equal(items.at(-1), 'Question 103');
});

test('a damaged history file never blocks submission or gets overwritten', t => {
  const { open, file, warnings } = fixture(t);
  const history = open();
  history.remember('first');
  writeFileSync(file, '[bad data');
  assert.deepEqual(history.load(), []);
  history.remember('next');
  assert.equal(warnings.length, 1);
  assert.equal(readFileSync(file, 'utf8'), '[bad data');
});
