#!/usr/bin/env node
// Wires scripts/fenrir-hook.cjs into:
// - Claude Code: ~/.claude/settings.json (UserPromptSubmit, Stop, Notification, SubagentStart, SubagentStop)
// - Antigravity CLI: ~/.gemini/config/hooks.json (SessionStart, PreInvocation, Stop)
// Flags: --claude (force Claude only), --agy (force Antigravity only).
// Without flags, wires each agent only if it is detected on this machine (~/.claude or claude; ~/.gemini or agy).
// Backs up existing files before writing; running it again changes nothing.
const cp = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const args = new Set(process.argv.slice(2));
const onlyClaude = args.has('--claude') && !args.has('--agy');
const onlyAgy = args.has('--agy') && !args.has('--claude');
const wantClaude = !onlyAgy;
const wantAgy = !onlyClaude;

const hookPath = path.join(__dirname, 'fenrir-hook.cjs');
const claudeCommand = `node ${hookPath}`;
const agyCommand = `node "${hookPath}" --agy`;

function hasBinary(name) {
  const r = cp.spawnSync('sh', ['-c', `command -v ${name} >/dev/null 2>&1`]);
  return r.status === 0;
}

function writeWithBackup(filePath, data) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  let backup = null;
  if (fs.existsSync(filePath)) {
    backup = `${filePath}.bak-fenrir-${Date.now()}`;
    fs.copyFileSync(filePath, backup);
  }
  const tmp = `${filePath}.fenrir-tmp`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n');
  fs.renameSync(tmp, filePath);
  return backup;
}

function wireClaude(explicit) {
  const claudeDir = path.join(os.homedir(), '.claude');
  const settingsPath = path.join(claudeDir, 'settings.json');
  if (!explicit && !fs.existsSync(settingsPath) && !fs.existsSync(claudeDir) && !hasBinary('claude')) {
    console.log('claude: not detected (~/.claude or claude not found); skipped (pass --claude to force)');
    return;
  }
  const settings = fs.existsSync(settingsPath) ? JSON.parse(fs.readFileSync(settingsPath, 'utf8')) : {};
  settings.hooks = settings.hooks || {};

  let changed = false;
  for (const event of ['UserPromptSubmit', 'Stop', 'Notification', 'SubagentStart', 'SubagentStop']) {
    const groups = (settings.hooks[event] = settings.hooks[event] || []);
    const wired = groups.some((g) => (g.hooks || []).some((h) => (h.command || '').includes('fenrir-hook.cjs')));
    if (!wired) {
      groups.push({ hooks: [{ type: 'command', command: claudeCommand, timeout: 5 }] });
      changed = true;
    }
  }
  if (!changed) {
    console.log('claude: fenrir hooks already wired');
    return;
  }
  const backup = writeWithBackup(settingsPath, settings);
  console.log(`claude: wired fenrir hooks${backup ? `; backup at ${backup}` : ''}`);
}

function wireAgy(explicit) {
  const geminiDir = path.join(os.homedir(), '.gemini');
  const hooksPath = path.join(geminiDir, 'config', 'hooks.json');
  if (!explicit && !fs.existsSync(hooksPath) && !fs.existsSync(geminiDir) && !hasBinary('agy')) {
    console.log('agy: not detected (~/.gemini or agy not found); skipped (pass --agy to force)');
    return;
  }
  const hooks = fs.existsSync(hooksPath) ? JSON.parse(fs.readFileSync(hooksPath, 'utf8')) : {};
  if (typeof hooks !== 'object' || hooks === null || Array.isArray(hooks)) {
    throw new Error(`${hooksPath} is not a JSON object`);
  }
  hooks.fenrir = hooks.fenrir && typeof hooks.fenrir === 'object' && !Array.isArray(hooks.fenrir) ? hooks.fenrir : {};
  const entry = hooks.fenrir;

  let changed = false;
  if (entry.enabled !== true) {
    entry.enabled = true;
    changed = true;
  }
  // SessionStart, PreInvocation, Stop use a flat handler array (no matcher wrapper).
  for (const event of ['SessionStart', 'PreInvocation', 'Stop']) {
    const list = (entry[event] = Array.isArray(entry[event]) ? entry[event] : []);
    const wired = list.some((h) => (h.command || '').includes('fenrir-hook.cjs'));
    if (!wired) {
      list.push({ type: 'command', command: agyCommand, timeout: 5 });
      changed = true;
    }
  }

  if (!changed) {
    console.log('agy: fenrir hooks already wired');
    return;
  }
  const backup = writeWithBackup(hooksPath, hooks);
  console.log(`agy: wired fenrir hooks at ${hooksPath}${backup ? `; backup at ${backup}` : ''}`);
}

if (wantClaude) wireClaude(onlyClaude);
if (wantAgy) wireAgy(onlyAgy);
