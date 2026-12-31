#!/usr/bin/env node
'use strict';
/*
 * The iOS build's conversation with EAS, for build.sh. Every call goes through the pinned
 * eas-cli with --json, so the build reads EAS's own build object rather than scraping its console.
 * Machine output (a build id, a JSON file) goes to stdout or a file; everything for a person goes to
 * stderr, where pretty.js picks out lines that start "eas: ".
 *
 * Fields and statuses are those of eas-cli 27.11.0's BuildFragment (graphql/types/Build.js):
 * status NEW | IN_QUEUE | IN_PROGRESS | PENDING_CANCEL | FINISHED | ERRORED | CANCELED.
 *
 *   find     --profile P --hash H               a finished, unexpired build whose message carries
 *                                                kw:H, as JSON on stdout; nothing if there is none
 *   start    --profile P --message M            queues a build and prints its id
 *   wait     --id ID --out FILE [--logs DIR]    polls until the build ends; Ctrl+C or docker stop
 *                                                cancels it on EAS. Exit 0 finished, 2 errored,
 *                                                3 canceled
 *   env-has  --environment E --name N           exit 0 if the EAS environment has variable N
 *   simulator --id ID --name N                  a cloud iOS Simulator session running the build
 *   audit    --root DIR --list FILE             what `eas build` would upload from DIR, decided by
 *                                                eas-cli's own Ignore class (.easignore), as JSON;
 *                                                exit 5 if anything secret-looking is in it
 */
const { spawn } = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

const CWD = process.env.MB_MOBILE_DIR || '/workspace';
const FIREBASE_PLIST = `${process.env.MB_PREFIX || ''}GoogleService-Info.plist`;
const ID_FILE = '/tmp/mb-eas-build-id';
// How often a build's state is read: 15 s in the queue, 20 s while building. selftest.sh shortens
// it; nothing else sets it.
const POLL_MS = Number(process.env.MB_EAS_POLL_MS) || 0;

// A renderer killed by the same signal must not take this process with it mid-cancel.
for (const stream of [process.stdout, process.stderr]) stream.on('error', () => {});

const say = (text) => process.stderr.write(`eas: ${text}\n`);
const status = (text) => process.stderr.write(`eas: status ${text}\n`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const mins = (secs) => {
  const s = Math.max(0, Math.round(secs));
  return s < 90 ? `${s}s` : `${Math.floor(s / 60)}m${String(s % 60).padStart(2, '0')}s`;
};

function args() {
  const out = { _: process.argv[2] };
  for (let i = 3; i < process.argv.length; i += 2) out[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
  return out;
}

/** Runs eas with --json-style output: stdout parsed as JSON, stderr shown. */
function eas(argv, { timeoutMs = 0, quiet = false } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn('eas', argv, { cwd: CWD, stdio: ['ignore', 'pipe', quiet ? 'pipe' : 'inherit'] });
    let out = '';
    let err = '';
    child.stdout.on('data', (d) => (out += d));
    if (quiet) child.stderr.on('data', (d) => (err += d));
    const timer = timeoutMs ? setTimeout(() => child.kill('SIGTERM'), timeoutMs) : null;
    child.on('error', reject);
    child.on('close', (code) => {
      if (timer) clearTimeout(timer);
      if (code !== 0) {
        const e = new Error(`eas ${argv[0]} exited with ${code}${err ? `: ${err.trim().split('\n').slice(-3).join(' ')}` : ''}`);
        e.code = code;
        e.stdout = out;
        return reject(e);
      }
      resolve(out);
    });
  });
}

const json = (text) => {
  const trimmed = text.trim();
  return trimmed ? JSON.parse(trimmed) : null;
};

async function find({ profile, hash }) {
  const list = json(
    await eas(['build:list', '--platform', 'ios', '--status', 'finished', '--build-profile', profile,
      '--limit', '50', '--json', '--non-interactive'], { quiet: true }),
  ) || [];
  const now = Date.now() + 60 * 60 * 1000; // an artifact that expires within the hour is no use
  const hit = list.find(
    (b) =>
      typeof b.message === 'string' &&
      b.message.includes(`kw:${hash}`) &&
      (b.artifacts?.applicationArchiveUrl || b.artifacts?.buildUrl) &&
      (!b.expirationDate || Date.parse(b.expirationDate) > now),
  );
  if (hit) process.stdout.write(JSON.stringify(hit));
}

async function start({ profile, message }) {
  const out = json(
    await eas(['build', '--platform', 'ios', '--profile', profile, '--non-interactive', '--no-wait',
      '--json', '--message', message]),
  );
  const build = Array.isArray(out) ? out[0] : out;
  if (!build?.id) throw new Error('eas build printed no build id');
  fs.writeFileSync(ID_FILE, build.id);
  process.stdout.write(build.id);
}

function describe(b) {
  switch (b.status) {
    case 'NEW':
      return 'accepted by EAS, waiting for a queue slot';
    case 'IN_QUEUE': {
      const pos = b.queuePosition ? ` · position ${b.queuePosition}` : '';
      const eta = b.estimatedWaitTimeLeftSeconds ? ` · about ${mins(b.estimatedWaitTimeLeftSeconds)} left` : '';
      return `in the queue for a macOS worker${pos}${eta}`;
    }
    case 'IN_PROGRESS':
      return 'building on a macOS worker: install, prebuild, pod install, xcodebuild';
    case 'PENDING_CANCEL':
      return 'cancelling';
    default:
      return b.status.toLowerCase();
  }
}

async function wait({ id, out, logs }) {
  let cancelling = false;
  const cancel = async (signal) => {
    if (cancelling) return;
    cancelling = true;
    say(`${signal}: cancelling ${id} on EAS so it stops using the build quota`);
    try {
      await eas(['build:cancel', id, '--non-interactive'], { timeoutMs: 30000, quiet: true });
      say(`cancelled ${id}`);
    } catch (e) {
      say(`could not cancel ${id} (${e.message}). Cancel it at expo.dev, or: eas build:cancel ${id}`);
    }
    process.exit(130);
  };
  process.on('SIGINT', () => cancel('interrupted'));
  process.on('SIGTERM', () => cancel('stopped'));
  // From here this process owns cancelling. Until the marker exists, build.sh's trap does it.
  fs.writeFileSync('/tmp/mb-eas-wait-started', id);

  let last = '';
  let lastPrinted = 0;
  let failures = 0;
  let build;
  for (;;) {
    try {
      build = json(await eas(['build:view', id, '--json'], { quiet: true }));
      failures = 0;
    } catch (e) {
      if (cancelling) return;
      failures++;
      if (failures > 6) throw e;
      say(`could not read the build's state (${e.message.split('\n')[0]}), retrying`);
      await sleep(Math.min(60000, 5000 * 2 ** failures));
      continue;
    }
    if (cancelling) return;
    const text = describe(build);
    if (text !== last || Date.now() - lastPrinted > 120000) {
      status(text);
      last = text;
      lastPrinted = Date.now();
    }
    if (['FINISHED', 'ERRORED', 'CANCELED'].includes(build.status)) break;
    await sleep(POLL_MS || (build.status === 'IN_PROGRESS' ? 20000 : 15000));
  }

  fs.writeFileSync(out, JSON.stringify(build, null, 2) + '\n');
  const m = build.metrics || {};
  if (m.buildQueueTime || m.buildDuration) {
    say(`queued ${mins((m.buildQueueTime || 0) / 1000)}, built in ${mins((m.buildDuration || 0) / 1000)}`);
  }
  if (build.status === 'FINISHED') return;
  if (build.error) {
    process.stderr.write(`error: ${build.error.message}${build.error.errorCode ? ` (${build.error.errorCode})` : ''}\n`);
    if (build.error.docsUrl) say(`about this error: ${build.error.docsUrl}`);
  }
  if (logs) await saveLogs(build, logs);
  process.exit(build.status === 'CANCELED' ? 3 : 2);
}

async function download(url, file) {
  const res = await fetch(url);
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  fs.writeFileSync(file, Buffer.from(await res.arrayBuffer()));
}

/**
 * The worker's logs, saved beside the build, then the failing phase's last lines printed. EAS logs
 * are newline-delimited JSON ({ phase, msg, ... }); a line that is not JSON is kept as it is.
 */
async function saveLogs(build, dir) {
  fs.mkdirSync(dir, { recursive: true });
  const lines = [];
  for (const [i, url] of (build.logFiles || []).entries()) {
    const file = path.join(dir, `eas-build-${i + 1}.log`);
    try {
      await download(url, file);
      for (const raw of fs.readFileSync(file, 'utf8').split('\n')) {
        if (!raw.trim()) continue;
        try {
          const o = JSON.parse(raw);
          lines.push({ phase: o.phase || '', msg: String(o.msg ?? ''), err: (o.level || 0) >= 50 });
        } catch {
          lines.push({ phase: '', msg: raw, err: false });
        }
      }
    } catch (e) {
      say(`could not download log ${i + 1}: ${e.message}`);
    }
  }
  if (build.artifacts?.xcodeBuildLogsUrl) {
    try {
      await download(build.artifacts.xcodeBuildLogsUrl, path.join(dir, 'xcode-build-logs'));
    } catch (e) {
      say(`could not download the Xcode logs: ${e.message}`);
    }
  }
  say(`the worker's logs are in ${dir.replace(/^\/output\/?/, 'the run folder, ')}`);
  if (!lines.length) return;
  const failed = [...lines].reverse().find((l) => l.err)?.phase || lines.at(-1).phase;
  const phase = lines.filter((l) => l.phase === failed);
  const errors = phase.filter((l) => /error:|❌|\*\* (BUILD|ARCHIVE) FAILED|^\s*Error\b/.test(l.msg));
  say(`failed in phase ${failed || 'unknown'}; its last lines:`);
  for (const l of (errors.length ? errors : phase).slice(-30)) process.stderr.write(`${l.msg}\n`);
}

async function envHas({ environment, name }) {
  const out = await eas(['env:list', '--environment', environment, '--format', 'short'], { quiet: true });
  const has = out.split('\n').some((l) => l.startsWith(`${name}=`));
  process.exit(has ? 0 : 1);
}

async function simulator({ id, name }) {
  const avail = json(await eas(['sim:availability', '--json', '--non-interactive'], { quiet: true }));
  if (!avail?.available) {
    say(`EAS Simulator is not enabled for ${avail?.accountName || 'this account'}${avail?.billingUrl ? `: ${avail.billingUrl}` : ''}`);
    process.exit(4);
  }
  const session = json(
    await eas(['simulator:start', '--platform', 'ios', '--build-id', id, '--name', name,
      '--max-idle-time-minutes', '15', '--non-interactive', '--json']),
  );
  if (!session?.deviceRunSessionUrl) throw new Error('eas simulator:start printed no session URL');
  process.stdout.write(JSON.stringify({ id: session.id, url: session.deviceRunSessionUrl }));
}

// Never uploaded, whatever .easignore says. GoogleService-Info.plist is absent on purpose: it is the
// one git-ignored file an app with Firebase needs uploaded.
const SECRET = /(^|\/)\.env(\.[^/]*)?$|\.(p8|p12|jks|keystore|mobileprovision|pem)$|(^|\/)(google-services|credentials)\.json$/;
const isSecret = (rel) => SECRET.test(rel) && !rel.endsWith('.example');

/**
 * The file set `eas build` uploads, computed the way eas-cli 27.11.0 computes it
 * (vcs/local.js makeShallowCopyAsync: fs.cp filtered by Ignore.createForCopyingAsync), using the
 * very class from the pinned eas-cli in this image. So the list is what EAS would send.
 */
async function audit({ root, list }) {
  const { Ignore } = require('/opt/eas/node_modules/eas-cli/build/vcs/local.js');
  const ignore = await Ignore.createForCopyingAsync(root);
  const files = [];
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const abs = path.join(dir, entry.name);
      const rel = path.relative(root, abs);
      if (ignore.ignores(rel)) continue;
      if (entry.isDirectory()) walk(abs);
      else files.push({ rel, bytes: fs.lstatSync(abs).size });
    }
  };
  walk(root);
  files.sort((a, b) => a.rel.localeCompare(b.rel));
  fs.writeFileSync(list, files.map((f) => `${String(f.bytes).padStart(10)}  ${f.rel}`).join('\n') + '\n');
  // The binary's inputs are exactly what is uploaded, so their hash says whether a build is needed.
  const digest = crypto.createHash('sha256');
  for (const f of files) {
    const abs = path.join(root, f.rel);
    const content = fs.lstatSync(abs).isSymbolicLink() ? fs.readlinkSync(abs) : fs.readFileSync(abs);
    digest.update(`${f.rel}\0${crypto.createHash('sha256').update(content).digest('hex')}\n`);
  }
  const sections = {};
  for (const f of files) {
    const parts = f.rel.split('/');
    const key = parts.length > 2 && ['apps', 'packages'].includes(parts[0]) ? `${parts[0]}/${parts[1]}` : parts.length > 1 ? parts[0] : '(root files)';
    sections[key] = (sections[key] || 0) + f.bytes;
  }
  const secrets = files.map((f) => f.rel).filter(isSecret);
  process.stdout.write(
    JSON.stringify({
      files: files.length,
      bytes: files.reduce((n, f) => n + f.bytes, 0),
      sections: Object.entries(sections).sort((a, b) => b[1] - a[1]),
      secrets,
      contentHash: digest.digest('hex'),
      firebasePlist: files.some((f) => f.rel === FIREBASE_PLIST),
    }),
  );
  if (secrets.length) process.exit(5);
}

const commands = { find, start, wait, 'env-has': envHas, simulator, audit };
const a = args();
const run = commands[a._];
if (!run) {
  process.stderr.write(`usage: eas.js ${Object.keys(commands).join('|')} ...\n`);
  process.exit(64);
}
run(a).catch((e) => {
  process.stderr.write(`error: ${e.message}\n`);
  process.exit(typeof e.code === 'number' && e.code > 0 ? e.code : 1);
});
