#!/usr/bin/env node
/*
  decisions-hook.mjs - the Copilot app / Copilot CLI side of the DECISION LOG (2027-01-01, owner request).

  capture-decisions.ps1 (postToolUse) writes every answered ask_user round to <dir>/<session>.jsonl and renders the
  block <dir>/<session>.md (ps/hooks/lib/Decisions.ps1 owns the format). This hook only READS that block and puts it
  back where the Copilot CLI runtime lets a command hook put context (measured in the app, 2027-01-01, probe session
  0cf46535: sessionStart additionalContext reaches the model; userPromptTransformed modifiedTransformedPrompt is
  honoured; userPromptSubmitted output is dropped; preCompact is notification-only):

    node decisions-hook.mjs sessionStart           a session that already has decisions is started or resumed
                                                   -> {"additionalContext": <block>}
    node decisions-hook.mjs userPromptTransformed  the user typed a resume word ("continua", "continue", ...), or
                                                   the history was compacted since the block was last given
                                                   -> {"modifiedTransformedPrompt": <block> + <prompt>}
    node decisions-hook.mjs preCompact             marks <session>.compacted so the next prompt gets the block back

  Node, not PowerShell: userPromptTransformed runs on EVERY prompt of every app session, and a powershell.exe start
  cost 0.8-2.2 s on this machine under load (measured 2027-01-01) against ~0.1 s for node. The payload is the
  camelCase CLI format; a VS Code payload (hook_event_name present) is ignored - VS Code is served by
  user-prompt-resume.ps1. Silent (exit 0, no output) on anything else and on every error. The answer is pure-ASCII
  JSON (\uXXXX escapes), so no console code page can damage a Romanian answer.

  Store resolution is the same as lib/Decisions.ps1: CODAI_DECISIONS_DIR, else AGENTQ_HOME/decisions, else
  ~/.codai/decisions; the file name is the session id with every character outside [A-Za-z0-9._-] as '_'.
*/
import { readFileSync, existsSync, writeFileSync, unlinkSync, mkdirSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { homedir } from 'node:os';
import { pathToFileURL } from 'node:url';

// The same whole-prompt resume words user-prompt-resume.ps1 uses for VS Code.
const RESUME_WORDS = new Set(['continua', 'continue', 'try again', 'gata', 'da', 'go', 'done']);

export function decisionsDir(env = process.env) {
  if (env.CODAI_DECISIONS_DIR) return env.CODAI_DECISIONS_DIR;
  if (env.AGENTQ_HOME) return join(env.AGENTQ_HOME, 'decisions');
  const h = env.USERPROFILE || homedir();
  return h ? join(h, '.codai', 'decisions') : null;
}

export function sessionKey(id) {
  if (!id) return '';
  let k = String(id).replace(/[^A-Za-z0-9._-]/g, '_').replace(/^\.+|\.+$/g, '');
  if (k.length > 120) k = k.slice(0, 120);
  return k;
}

export function fold(s) {
  return String(s ?? '')
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .replace(/\s+/g, ' ')
    .trim();
}

// The text the user typed: the app wraps a prompt in <tag>...</tag> context blocks (browser_selection,
// static_preview_authoring, ...) before hooks see it.
export function userText(prompt) {
  let t = String(prompt ?? '');
  for (let i = 0; i < 8; i++) {
    const next = t.replace(/<([A-Za-z_][\w.-]*)(?:\s[^>]*)?>[\s\S]*?<\/\1>/g, ' ');
    if (next === t) break;
    t = next;
  }
  return t.trim();
}

export function isResumeWord(prompt) {
  return RESUME_WORDS.has(fold(userText(prompt)));
}

export function asciiJson(obj) {
  return JSON.stringify(obj).replace(/[\u007f-\uffff]/g, (c) => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0'));
}

function wrap(block, log) {
  return `<recorded_decisions>\n${block}\n</recorded_decisions>\n(session decision log: ${log})`;
}

// One event -> the JSON text to print, or '' for silence. Pure apart from the marker files in the store.
export function handle(event, payload, env = process.env) {
  if (!payload || typeof payload !== 'object') return '';
  if (payload.hook_event_name || payload.hookEventName) return '';
  const key = sessionKey(payload.sessionId ?? payload.session_id);
  const dir = decisionsDir(env);
  if (!key || !dir) return '';
  const md = join(dir, `${key}.md`);
  const compacted = join(dir, `${key}.compacted`);

  if (event === 'preCompact') {
    if (existsSync(join(dir, `${key}.jsonl`))) {
      mkdirSync(dir, { recursive: true });
      writeFileSync(compacted, new Date().toISOString() + '\n');
    }
    return '';
  }
  if (!existsSync(md)) return '';
  const block = readFileSync(md, 'utf8').trim();
  if (!block) return '';
  const log = join(dir, `${key}.jsonl`);

  if (event === 'sessionStart') {
    return asciiJson({
      additionalContext:
        'This session already holds decisions the user made; continue from them and do not ask them again.\n' +
        wrap(block, log),
    });
  }
  if (event === 'userPromptTransformed') {
    const afterCompaction = existsSync(compacted);
    if (!afterCompaction && !isResumeWord(payload.prompt)) return '';
    const base = typeof payload.transformedPrompt === 'string' && payload.transformedPrompt ? payload.transformedPrompt : '';
    if (!base) return '';
    if (afterCompaction) {
      try {
        unlinkSync(compacted);
      } catch {
        /* a marker that cannot be removed only repeats the block once more */
      }
    }
    // agent-core decision_log rule `reinject`: the block goes AHEAD of the prompt it precedes, so the user's own
    // words stay the last thing the model reads.
    return asciiJson({ modifiedTransformedPrompt: `${wrap(block, log)}\n\n${base}` });
  }
  return '';
}

function main() {
  const event = process.argv[2] || '';
  let raw = '';
  try {
    raw = readFileSync(0, 'utf8');
  } catch {
    return;
  }
  if (raw.charCodeAt(0) === 0xfeff) raw = raw.slice(1);
  let payload = null;
  try {
    payload = JSON.parse(raw);
  } catch {
    return;
  }
  const out = handle(event, payload);
  if (out) process.stdout.write(out);
}

const invokedDirectly = (() => {
  try {
    // Case-insensitive: Windows drive letters and folders can differ in case between argv and import.meta.url.
    return pathToFileURL(resolve(process.argv[1] ?? '')).href.toLowerCase() === import.meta.url.toLowerCase();
  } catch {
    return false;
  }
})();
if (invokedDirectly) {
  try {
    main();
  } catch {
    /* fail open: a decision hook must never break the prompt it serves */
  }
}
