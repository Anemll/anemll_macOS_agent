import { randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const limit = 100; // Pi's editor holds 100 items, oldest added first.

function recallable(text) {
  if (typeof text !== "string" || !text.trim() || Buffer.byteLength(text) > 8192) return false;
  if (/[\x00-\x08\x0b-\x1f\x7f-\x9f]/.test(text)) return false;
  if (/^(?:!|\/(?!mac(?:\s|$))|\/mac\s+set(?:\s|$))/i.test(text)) return false;
  const token = process.env.ANEMLL_TOKEN;
  if (token && text.includes(token)) return false;
  // Also skip expired host tokens and common inline credentials. This is
  // best effort. Use --no-history for prompts containing private data.
  return !/\b[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\b|\bbearer\s+\S|(?:token|password|secret|api[_-]?key)\s*[:=]/i.test(text);
}

export function promptHistory(agentDir, warn) {
  const dir = join(agentDir, "pi-mac");
  const file = join(dir, "prompts.json");
  let failed = false;
  function unavailable() {
    if (!failed) warn("Prompt history unavailable. Using in-memory recall for this run.");
    failed = true;
  }
  function load() {
    if (failed) return [];
    try {
      const items = JSON.parse(readFileSync(file, "utf8"));
      if (!Array.isArray(items)) throw new Error("Invalid history");
      return items.filter(recallable).slice(-limit);
    } catch (error) {
      if (error.code !== "ENOENT") unavailable();
      return [];
    }
  }
  function remember(input) {
    const text = input.trim();
    if (failed || !recallable(text)) return;
    // Read at submission time so a second terminal sees recent changes.
    const items = load();
    if (failed || items.at(-1) === text) return;
    const next = [...items.filter(item => item !== text), text].slice(-limit);
    const temp = join(dir, randomUUID() + ".tmp");
    try {
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      writeFileSync(temp, JSON.stringify(next) + "\n", { mode: 0o600, flag: "wx" });
      renameSync(temp, file);
    } catch {
      try { unlinkSync(temp); } catch {}
      unavailable();
    }
  }
  return { load, remember };
}
