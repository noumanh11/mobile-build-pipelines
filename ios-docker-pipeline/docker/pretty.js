#!/usr/bin/env node
'use strict';
/*
 * The build's log renderer. Everything the build prints arrives on stdin, and it produces two
 * views of it:
 *
 *   build.log    the complete stream: every line, colour codes stripped, nothing filtered.
 *                This is the record to search when something goes wrong.
 *   the console  a view for a person. lib.sh's events (stages, steps, warnings, the summary)
 *                drawn in colour; tool output dimmed behind a gutter; Gradle, Metro and Hermes
 *                milestones picked out; a live status line on a terminal; and the known noise
 *                (C/C++ and Kotlin warnings, Hermes undeclared-global warnings, pnpm progress
 *                ticks) counted instead of printed. MB_VERBOSE=1 prints every tool line too.
 *
 * Events are lines that start with \x1e, written by mb_event in lib.sh:
 *   \x1e<kind>\t<field>\t<field>...
 * Every other line is tool output.
 *
 * It must never take the build down, so a line it cannot handle is passed through unchanged.
 */
const fs = require('node:fs');
const readline = require('node:readline');

if (process.argv[2] === '--check') process.exit(0);

const LOG_FILE = process.env.MB_LOG_FILE || '/output/build.log';
const VERBOSE = process.env.MB_VERBOSE === '1';
const TTY = Boolean(process.stdout.isTTY) || process.env.MB_FORCE_TTY === '1';
const COLOR = TTY && !('NO_COLOR' in process.env);
const START = Date.now();
const EVENT = '\x1e';

const logFd = fs.openSync(LOG_FILE, 'a');
const ANSI = /\x1B\[[0-9;?]*[ -/]*[@-~]/g;
const strip = (s) => String(s).replace(ANSI, '');

// ---------------------------------------------------------------------------------------------
// Colour and layout
// ---------------------------------------------------------------------------------------------

const sgr = (code) => (s) => (COLOR ? `\x1b[${code}m${s}\x1b[0m` : String(s));
const c = {
  bold: sgr('1'),
  dim: sgr('2'),
  gray: sgr('90'),
  red: sgr('31'),
  green: sgr('32'),
  yellow: sgr('33'),
  magenta: sgr('35'),
  cyan: sgr('36'),
  boldRed: sgr('1;31'),
  boldGreen: sgr('1;32'),
  boldYellow: sgr('1;33'),
  boldCyan: sgr('1;36'),
  boldMagenta: sgr('1;35'),
};

const width = () => Math.max(72, Math.min(process.stdout.columns || 100, 110));
const len = (s) => [...strip(s)].length;
const pad = (s, n) => s + ' '.repeat(Math.max(0, n - len(s)));
const lpad = (s, n) => ' '.repeat(Math.max(0, n - len(s))) + s;
const dur = (secs) => {
  const s = Math.max(0, Math.round(Number(secs) || 0));
  return `${Math.floor(s / 60)}m${String(s % 60).padStart(2, '0')}s`;
};
const clock = () => {
  const s = Math.floor((Date.now() - START) / 1000);
  return `${String(Math.floor(s / 60)).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}`;
};
const size = (b) => {
  if (b >= 1073741824) return `${(b / 1073741824).toFixed(2)} GB`;
  if (b >= 1048576) return `${(b / 1048576).toFixed(1)} MB`;
  return `${Math.max(1, Math.round(b / 1024))} KB`;
};
const BLOCKS = ' ▏▎▍▌▋▊▉█';
const bar = (value, max, cells) => {
  if (!max || value <= 0) return '';
  const eighths = Math.max(1, Math.round((value / max) * cells * 8));
  return '█'.repeat(Math.floor(eighths / 8)) + (eighths % 8 ? BLOCKS[eighths % 8] : '');
};

// ---------------------------------------------------------------------------------------------
// Output: the console and the log are written separately, and only ever through these.
// ---------------------------------------------------------------------------------------------

let statusShown = false;
let lastConsole = Date.now();

function toLog(line) {
  try {
    fs.writeSync(logFd, strip(line).replace(/\r/g, '') + '\n');
  } catch {
    /* a full disk must not kill the build's console */
  }
}

function toConsole(line) {
  clearStatus();
  process.stdout.write(line + '\n');
  lastConsole = Date.now();
  drawStatus();
}

function both(consoleLine, logLine) {
  toLog(logLine === undefined ? consoleLine : logLine);
  toConsole(consoleLine);
}

// ---------------------------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------------------------

const stage = { num: 0, total: 0, title: '', kind: 'generic', start: Date.now(), active: false };
const stages = []; // { num, title, seconds, detail }
const artifacts = [];
const parts = [];
const stats = [];
const recentHidden = [];
let finished = false;

const gradle = {
  tasks: 0, run: 0, cached: 0, upToDate: 0, noSource: 0, current: '', download: '',
  kotlinWarnings: 0, javacWarnings: 0, javaNotes: 0, cxxWarnings: 0, hermesWarnings: 0,
  manifestNotices: 0, expoModules: 0, failure: false, highlights: false, skip: 0,
  // Gradle's plain console prints "> Task :x" again each time a task resumes output, so tasks
  // and milestones are counted once per path.
  seen: new Set(),
  // Gradle's own closing count ("938 actionable tasks: ..."), preferred to ours when present.
  summary: '',
  // An indented line straight after a hidden warning is that warning's continuation.
  lastHiddenWarning: false,
  metaspace: false,
};
const pnpm = { progress: '', scripts: 0 };
// iOS only: the cloud build's state as eas.js reports it ("eas: ..." lines), for the status line.
const eas = { status: '' };

function kindOf(title) {
  if (/^Gradle/.test(title)) return 'gradle';
  if (/^Dependencies/.test(title)) return 'pnpm';
  if (/prebuild/.test(title)) return 'expo';
  if (/^(Cloud build|Submit|Reuse|Cloud simulator)/.test(title)) return 'eas';
  if (/expo export/.test(title)) return 'export';
  return 'generic';
}

function context() {
  if (stage.kind === 'gradle') {
    if (gradle.download) return gradle.download;
    const tasks = gradle.tasks ? `${gradle.tasks} tasks` : 'configuring';
    return gradle.current ? `${tasks} · ${gradle.current}` : tasks;
  }
  if (stage.kind === 'pnpm') return pnpm.progress;
  if (stage.kind === 'eas') return eas.status;
  return '';
}

// ---------------------------------------------------------------------------------------------
// Live status line (terminal) and heartbeat (log capture, CI)
// ---------------------------------------------------------------------------------------------

const SPIN = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
let spin = 0;

function drawStatus() {
  if (!TTY || !stage.active || finished) return;
  const elapsed = dur((Date.now() - stage.start) / 1000);
  const ctx = context();
  let text = `${SPIN[spin % SPIN.length]} ${stage.num}/${stage.total} ${stage.title} · ${elapsed}${ctx ? ' · ' + ctx : ''}`;
  const max = (process.stdout.columns || 100) - 1;
  const chars = [...text];
  if (chars.length > max) text = chars.slice(0, max - 1).join('') + '…';
  const [head, ...rest] = [...text];
  process.stdout.write('\r\x1b[2K' + c.cyan(head) + c.gray(rest.join('')));
  statusShown = true;
}

function clearStatus() {
  if (statusShown) {
    process.stdout.write('\r\x1b[2K');
    statusShown = false;
  }
}

setInterval(
  () => {
    spin++;
    if (TTY) {
      drawStatus();
    } else if (stage.active && !finished && Date.now() - lastConsole > 60000) {
      const ctx = context();
      toConsole(c.gray(`    … ${stage.title} still running, ${dur((Date.now() - stage.start) / 1000)}${ctx ? ': ' + ctx : ''}`));
    }
  },
  TTY ? 120 : 5000,
).unref();

// ---------------------------------------------------------------------------------------------
// Events from lib.sh
// ---------------------------------------------------------------------------------------------

function rule(colour, title, right) {
  const left = `━━ ${title} `;
  const tail = right ? ` ${right}` : '';
  const fill = Math.max(4, width() - len(left) - len(tail));
  return colour(left + '━'.repeat(fill)) + c.gray(tail);
}

function stageDetail(kind) {
  if (kind === 'gradle' && gradle.tasks) {
    const lines = [
      gradle.summary
        ? `Gradle: ${gradle.summary}`
        : `${gradle.tasks} tasks: ${gradle.run} executed, ${gradle.cached} from the build cache, ${gradle.upToDate} up to date`,
    ];
    const warn = [];
    if (gradle.kotlinWarnings) warn.push(`${gradle.kotlinWarnings} Kotlin`);
    if (gradle.javacWarnings) warn.push(`${gradle.javacWarnings} javac`);
    if (gradle.cxxWarnings) warn.push(`${gradle.cxxWarnings} C/C++`);
    if (gradle.hermesWarnings) warn.push(`${gradle.hermesWarnings} Hermes`);
    if (gradle.manifestNotices) warn.push(`${gradle.manifestNotices} manifest merger`);
    if (warn.length) lines.push(`warnings from third-party libraries, expected: ${warn.join(' · ')}. Full text in build.log`);
    return lines;
  }
  return [];
}

function onEvent(kind, f) {
  switch (kind) {
    case 'stage': {
      stage.num = Number(f[0]);
      stage.total = Number(f[1]);
      stage.title = f[2];
      stage.kind = kindOf(f[2]);
      stage.start = Date.now();
      stage.active = true;
      toConsole('');
      both(rule(c.boldCyan, `${f[0]}/${f[1]}  ${f[2]}`, `+${clock()}`), `[${f[0]}/${f[1]}] ${f[2]}`);
      break;
    }
    case 'stage_end': {
      const seconds = Number(f[3]);
      const detail = stageDetail(kindOf(f[2]));
      stages.push({ num: f[0], title: f[2], seconds });
      stage.active = false;
      both(`  ${c.green('✔')} ${c.bold(f[2])} ${c.gray(dur(seconds))}`, `    [${f[0]}/${f[1]}] ${f[2]}: ${dur(seconds)}`);
      for (const d of detail) both(`    ${c.gray(d)}`);
      break;
    }
    case 'info':
      both(`  ${c.cyan('▸')} ${f[0]}`, `==> ${f[0]}`);
      break;
    case 'note':
      both(`    ${c.gray(f[0])}`, `    ${f[0]}`);
      break;
    case 'kv':
      both(`    ${c.gray(pad(f[0], 15))} ${f[1]}`, `    ${pad(f[0], 15)} ${f[1]}`);
      break;
    case 'step':
      both(`  ${c.magenta('◆')} ${f[0]}`, `--> ${f[0]}`);
      break;
    case 'ok':
      both(`  ${c.green('✔')} ${f[0]}`, `OK: ${f[0]}`);
      break;
    case 'warn':
      both(`  ${c.boldYellow('⚠')} ${c.yellow(f[0])}`, `WARNING: ${f[0]}`);
      break;
    case 'error':
      both(`  ${c.boldRed('✖')} ${c.red(f[0])}`, `ERROR: ${f[0]}`);
      break;
    case 'artifact':
      artifacts.push({ name: f[0], bytes: Number(f[1]), sha: f[2] });
      break;
    case 'part':
      parts.push({ label: f[0], bytes: Number(f[1]) });
      break;
    case 'stat':
      stats.push({ label: f[0], value: f[1] });
      break;
    case 'failed':
      renderFailure(f);
      break;
    case 'done':
      renderSummary(f);
      break;
    default:
      both(`  ${f.join(' ')}`);
  }
}

function renderSummary(f) {
  finished = true;
  const total = Number(f[0]);
  const subtitle = f[1] || '';
  const w = width();
  const heading = `  ✔ BUILD SUCCEEDED   ${subtitle}`;
  both('');
  both(c.green('━'.repeat(w)), '='.repeat(w));
  both(c.boldGreen(pad(heading, w - 10)) + c.bold(lpad(dur(total), 10)), pad(heading, w - 10) + lpad(dur(total), 10));
  both(c.green('━'.repeat(w)), '='.repeat(w));

  if (stages.length) {
    both(c.bold('  Stages'), '  Stages');
    const max = Math.max(...stages.map((s) => s.seconds));
    for (const s of stages) {
      const left = `    ${lpad(String(s.num), 2)}  ${pad(s.title, 34)} ${lpad(dur(s.seconds), 7)}  `;
      both(left + c.cyan(bar(s.seconds, max, 28)), left + bar(s.seconds, max, 28));
    }
  }
  if (artifacts.length) {
    both(c.bold('  Artifact'), '  Artifact');
    for (const a of artifacts) {
      both(`    ${c.boldGreen(a.name)}`, `    ${a.name}`);
      both(`    ${c.gray(`${size(a.bytes)} · sha256 ${a.sha}`)}`, `    ${size(a.bytes)} · sha256 ${a.sha}`);
    }
  }
  if (parts.length) {
    both(c.bold('  Inside it'), '  Inside it');
    const max = Math.max(...parts.map((p) => p.bytes));
    for (const p of parts.sort((a, b) => b.bytes - a.bytes)) {
      const left = `    ${pad(p.label, 34)} ${lpad(size(p.bytes), 9)}  `;
      both(left + c.magenta(bar(p.bytes, max, 28)), left + bar(p.bytes, max, 28));
    }
  }
  if (stats.length) {
    both(c.bold('  Details'), '  Details');
    for (const s of stats) both(`    ${c.gray(pad(s.label, 15))} ${s.value}`, `    ${pad(s.label, 15)} ${s.value}`);
  }
  both(c.green('━'.repeat(w)), '='.repeat(w));
}

function renderFailure(f) {
  finished = true;
  const [num, total, title, rc, cmd, line, stageSecs, totalSecs, file] = f;
  const w = width();
  if (!VERBOSE && recentHidden.length) {
    toConsole('');
    toConsole(c.gray('  last tool output before the failure (all of it is in build.log):'));
    for (const l of recentHidden.slice(-15)) toConsole(c.gray(`    │ ${l}`));
  }
  both('');
  both(c.red('━'.repeat(w)), '='.repeat(w));
  both(`  ${c.boldRed(`✖ BUILD FAILED in stage ${num}/${total}: ${title}`)}`, `  BUILD FAILED in stage ${num}/${total}: ${title}`);
  both(c.red('━'.repeat(w)), '='.repeat(w));
  const rows = [
    ['exit code', rc],
    ['command', `${cmd} (${file || 'build.sh'} line ${line})`],
    ['stage time', dur(stageSecs)],
    ['total time', dur(totalSecs)],
    ['full log', 'build.log in the run folder'],
  ];
  for (const [k, v] of rows) both(`    ${c.gray(pad(k, 12))} ${v}`, `    ${pad(k, 12)} ${v}`);
}

// ---------------------------------------------------------------------------------------------
// Tool output. Each rule returns [action, text]:
//   hide   counted or known noise: console never shows it (unless MB_VERBOSE=1)
//   show   ordinary tool output: dimmed behind a gutter
//   step   a milestone worth seeing: drawn like an event
//   ok, warn, error
// ---------------------------------------------------------------------------------------------

function gradleMilestone(task, outcome) {
  const parts = task.split(':');
  const name = parts.pop();
  const project = parts.filter(Boolean).join(':') || 'root';
  let m;
  if (/^createBundle\w+JsAndAssets$/.test(name)) return 'JavaScript bundle: Metro, then the Hermes bytecode compiler';
  if ((m = /^buildCMake\w*\[(.+)\]$/.exec(name))) return outcome ? null : `C++ ${project} [${m[1]}]`;
  if (project !== 'app' || outcome) return null;
  if (/^compile\w+Kotlin$/.test(name)) return 'compiling the app module (Kotlin)';
  if (/^mergeDex\w+$/.test(name)) return 'dexing: Java bytecode to Android DEX';
  if (/^merge\w+NativeLibs$/.test(name)) return 'merging native libraries for every ABI';
  if (/^lintVitalAnalyze\w+$/.test(name)) return 'lint vital checks';
  if (/^package(Release|Debug)$/.test(name)) return 'packaging the APK';
  if (/^package\w+Bundle$/.test(name)) return 'packaging the App Bundle';
  if (/^sign\w+Bundle$/.test(name)) return 'signing the App Bundle';
  return null;
}

function classifyGradle(t) {
  const g = gradle;
  const result = classifyGradleLine(t);
  g.lastHiddenWarning = result[0] === 'hide' && result[2] === 'warning';
  return result;
}

function classifyGradleLine(t) {
  const g = gradle;
  if (g.failure) return t.trim() ? ['error', t] : ['hide'];
  if (g.skip > 0) {
    g.skip--;
    return ['hide', t, 'warning'];
  }
  if (g.lastHiddenWarning && /^\s+\S/.test(t)) return ['hide', t, 'warning'];
  let m;
  if ((m = /^> Task (\S+)(?: (UP-TO-DATE|FROM-CACHE|NO-SOURCE|SKIPPED))?\s*$/.exec(t))) {
    g.current = m[1];
    g.download = '';
    if (g.seen.has(m[1])) return ['hide'];
    g.seen.add(m[1]);
    g.tasks++;
    if (!m[2]) g.run++;
    else if (m[2] === 'FROM-CACHE') g.cached++;
    else if (m[2] === 'UP-TO-DATE') g.upToDate++;
    else g.noSource++;
    const milestone = gradleMilestone(m[1], m[2]);
    return milestone ? ['step', milestone] : ['hide'];
  }
  if ((m = /^> Configure project (\S+)/.exec(t))) {
    g.current = `configuring ${m[1]}`;
    return ['hide'];
  }
  if (/^C\/C\+\+: /.test(t)) {
    if (/\berror: /.test(t)) return ['error', t];
    if (/\bwarning: /.test(t)) g.cxxWarnings++;
    return ['hide'];
  }
  if (/^w: /.test(t)) {
    g.kotlinWarnings++;
    return ['hide', t, 'warning'];
  }
  if (/^e: /.test(t)) return ['error', t];
  if (/^Note: /.test(t)) {
    g.javaNotes++;
    return ['hide'];
  }
  // javac prints the location, the source line and a caret, then "N warnings" at the end.
  if (/\.java:\d+: warning: /.test(t)) {
    g.javacWarnings++;
    g.skip = 2;
    return ['hide', t, 'warning'];
  }
  if (/^\d+ warnings?$/.test(t)) return ['hide'];
  // The manifest merger's notices about library manifests: a header line, then indented detail.
  if (/AndroidManifest\.xml(:[\d:-]+)? Warning:$/.test(t)) {
    g.manifestNotices++;
    return ['hide', t, 'warning'];
  }
  if (/^(package=".*" found in source AndroidManifest\.xml|Recommendation: remove package=)/.test(t)) {
    if (/^package=/.test(t)) g.manifestNotices++;
    return ['hide'];
  }
  // Gradle's daemon health check. With --no-daemon the daemon is single-use, so expiring after
  // this build costs nothing; it is surfaced once because it means metaspace ran close to its cap.
  if (/^The Daemon will expire after the build after running out of JVM Metaspace/.test(t)) {
    g.metaspace = true;
    return ['warn', 'the Gradle JVM came close to its 1 GiB metaspace limit. Harmless with a single-use daemon; raise MaxMetaspaceSize in build.sh if a build ever fails with Metaspace'];
  }
  if (
    g.metaspace &&
    /^(The project memory settings|The daemon will restart|These settings can be adjusted|The currently configured max heap|For more information on how to set these values|To disable this warning)/.test(t)
  ) {
    return ['hide'];
  }
  // Hermes prints three lines per warning: location, source excerpt, caret.
  if (/\.bundle:\d+:\d+: warning: /.test(t)) {
    g.hermesWarnings++;
    g.skip = 2;
    return ['hide', t, 'warning'];
  }
  if (/\.bundle:\d+:\d+: error: /.test(t)) return ['error', t];
  if ((m = /^Downloading (https?:\/\/\S+)/.exec(t))) {
    const v = /gradle-([\d.]+)-(?:all|bin)\.zip/.exec(m[1]);
    g.download = 'downloading';
    return ['step', v ? `downloading Gradle ${v[1]}, first build only (it is cached afterwards)` : `downloading ${m[1]}`];
  }
  if (/^\.*\d+%/.test(t) || /^\.{3,}/.test(t)) {
    const p = t.match(/\d+%/g);
    if (p) g.download = `downloading Gradle ${p[p.length - 1]}`;
    return ['hide'];
  }
  if (/^Welcome to Gradle/.test(t)) return ['hide'];
  if (/^Here are the highlights/.test(t)) {
    g.highlights = true;
    return ['hide'];
  }
  if (g.highlights) {
    if (/^For more details see/.test(t)) g.highlights = false;
    return ['hide'];
  }
  if (/^(To honour the JVM settings|Daemon will be stopped|Starting a Gradle Daemon)/.test(t)) return ['hide'];
  if (/^Using expo modules/.test(t)) return ['hide'];
  if (/^\s+- \S+ \([\w.-]+\)$/.test(t)) {
    g.expoModules++;
    return ['hide'];
  }
  if (/^(Android gradle plugin|Gradle): /.test(t)) return ['hide'];
  if (/^(Warning: SDK processing|WARNING: platform-tools package is not installed|Setting the namespace via the package attribute)/.test(t)) {
    return ['hide'];
  }
  if (/^Starting Metro Bundler/.test(t)) return ['step', 'Metro is bundling the JavaScript'];
  if ((m = /^Android Bundled (\d+)ms .*\((\d+) modules\)/.exec(t))) {
    return ['ok', `JavaScript bundled: ${m[2]} modules in ${(Number(m[1]) / 1000).toFixed(1)}s`];
  }
  if ((m = /^Copying (\d+) asset files/.exec(t))) return ['note', `${m[1]} image and font assets copied into the bundle`];
  if (/^(Writing (bundle|sourcemap) output to|Done writing (bundle|sourcemap) output)/.test(t)) return ['hide'];
  if ((m = /^BUILD SUCCESSFUL in (.+)$/.exec(t))) return ['ok', `Gradle finished: BUILD SUCCESSFUL in ${m[1]}`];
  if ((m = /^(\d+ actionable tasks?: .+)$/.exec(t))) {
    g.summary = m[1];
    return ['hide'];
  }
  if (/^FAILURE: /.test(t)) {
    g.failure = true;
    return ['error', t];
  }
  if (/^BUILD FAILED/.test(t)) return ['error', t];
  if (!t.trim()) return ['hide'];
  if (/\b(error|exception)\b/i.test(t)) return ['error', t];
  if (/\bwarning\b/i.test(t)) return ['warn', t];
  return ['show', t];
}

function classifyPnpm(t) {
  let m;
  if ((m = /^Progress: resolved (\d+), reused (\d+), downloaded (\d+), added (\d+)(, done)?/.exec(t))) {
    pnpm.progress = `${m[1]} resolved · ${m[2]} reused · ${m[3]} downloaded · ${m[4]} linked`;
    if (m[5]) return ['note', `${m[1]} packages: ${m[2]} reused from the store, ${m[3]} downloaded`];
    return ['hide'];
  }
  if (/^\.\s+\|\s+[+-]\d+/.test(t)) return ['hide'];
  if (/^npm warn deprecated/i.test(t)) return ['hide'];
  if (/^npm warn /i.test(t)) return ['warn', t];
  if (/^npm (error|ERR!)/.test(t)) return ['error', t];
  if (/^(added|changed|up to date)\b.* packages?\b/.test(t)) return ['ok', t];
  if ((m = /^Done in (.+)$/.exec(t))) return ['ok', `pnpm install finished in ${m[1]}`];
  if (/^\.{3}\/\S+ (pre|post)?install(\$| )/.test(t)) {
    pnpm.scripts++;
    return VERBOSE ? ['show', t] : ['hide'];
  }
  if (/ERR_PNPM|\bERROR\b/.test(t)) return ['error', t];
  if (/\bWARN\b/.test(t)) return ['warn', t.trim()];
  if (!t.trim()) return ['hide'];
  return ['show', t];
}

function classifyExpo(t) {
  if (/^- /.test(t) || /^Git status is dirty/.test(t)) return ['hide'];
  if (/^✔ /.test(t)) return ['ok', t.slice(2)];
  if (/^» /.test(t)) return ['warn', t.slice(2)];
  if (!t.trim()) return ['hide'];
  return ['show', t];
}

// EAS CLI writes its progress to stderr (stdout carries only the JSON eas.js parses), and
// eas.js prefixes its own status lines with "eas: ". Xcode errors arrive in the failed build's logs,
// which eas.js prints through here too.
function classifyEas(t) {
  const s = t.trim();
  let m;
  if (!s) return ['hide'];
  if ((m = /^eas: status (.+)$/.exec(s))) {
    eas.status = m[1];
    return ['note', m[1]];
  }
  if ((m = /^eas: (.+)$/.exec(s))) return ['step', m[1]];
  if (/without version control system is not recommended/.test(s)) return ['hide'];
  if (/^★ eas-cli@\S+ is now available|^To upgrade, run/.test(s)) return ['hide'];
  if (/^(Compressing project files|Uploading to EAS|Uploaded to EAS)/.test(s)) return ['step', s.replace(/^[-✔✓]\s*/, '')];
  if (/^[✔✓] /.test(s)) return ['ok', s.slice(2)];
  if (/^❌|\berror:|^\*\* (BUILD|ARCHIVE) FAILED/.test(s)) return ['error', s];
  if (/^(Error|EasCommandError|CommandError)\b|\bERR_/.test(s)) return ['error', s];
  if (/^(⚠️?|warning:|Warning:)/.test(s)) return ['warn', s.replace(/^⚠️?\s*/, '')];
  return ['show', t];
}

// expo export lists every asset it copies, one line each, with its size. The bundle lines are the
// milestones; the asset list is in build.log.
function classifyExport(t) {
  const s = t.trim();
  if (!s) return ['hide'];
  if (/\.(hbc|js)\s+\([\d.]+\s*[KM]?B\)$/.test(s)) return ['ok', `bundle ${s}`];
  if (/\(\d+ variations? \| [\d.]+\s*[KM]?B\)$|\([\d.]+\s*[KM]?B\)$/.test(s)) return ['hide'];
  if (/^› (Assets|Files) \(\d+\)/.test(s)) return ['note', s.slice(2)];
  if (/^(›|Exported:|Starting Metro|Static rendering)/.test(s)) return ['show', t];
  if (/^iOS (node_modules|Bundled|Bundling)/.test(s)) return ['note', s];
  if (/\b(error|Error)\b/.test(s)) return ['error', t];
  if (/^(warning|⚠)/i.test(s)) return ['warn', s];
  return ['show', t];
}

function classifyGeneric(t) {
  if (!t.trim()) return ['hide'];
  if (/\b(error|fatal)\b/i.test(t)) return ['error', t];
  if (/^\s*(WARN|WARNING|warning)\b/.test(t)) return ['warn', t.trim()];
  return ['show', t];
}

function onTool(raw) {
  toLog(raw);
  const text = strip(raw).replace(/\r$/, '');
  const t = text.includes('\r') ? text.split('\r').pop() : text;
  let action;
  let shown;
  switch (stage.kind) {
    case 'gradle':
      [action, shown] = classifyGradle(t);
      break;
    case 'pnpm':
      [action, shown] = classifyPnpm(t);
      break;
    case 'expo':
      [action, shown] = classifyExpo(t);
      break;
    case 'eas':
      [action, shown] = classifyEas(t);
      break;
    case 'export':
      [action, shown] = classifyExport(t);
      break;
    default:
      [action, shown] = classifyGeneric(t);
  }
  if (action === 'hide') {
    if (t.trim()) {
      recentHidden.push(t);
      if (recentHidden.length > 40) recentHidden.shift();
    }
    if (!VERBOSE) return;
    action = 'show';
    shown = t;
  }
  switch (action) {
    case 'step':
      toConsole(`  ${c.magenta('◆')} ${shown}`);
      break;
    case 'ok':
      toConsole(`  ${c.green('✔')} ${shown}`);
      break;
    case 'note':
      toConsole(`    ${c.gray(shown)}`);
      break;
    case 'warn':
      toConsole(`  ${c.yellow('⚠')} ${c.yellow(shown)}`);
      break;
    case 'error':
      toConsole(`  ${c.red('│')} ${c.red(shown)}`);
      break;
    default:
      toConsole(`    ${c.gray('│')} ${c.dim(shown)}`);
  }
}

// ---------------------------------------------------------------------------------------------
// Main loop
// ---------------------------------------------------------------------------------------------

// Ctrl+C or docker stop reaches every process in the container (the iOS image sets
// TINI_KILL_PROCESS_GROUP so its cloud build can cancel itself). The renderer outlives the signal and
// ends when the build's output does, so build.log records what the build did on the way down.
process.on('SIGINT', () => {});
process.on('SIGTERM', () => {});

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  try {
    if (line.startsWith(EVENT)) {
      const [kind, ...fields] = line.slice(1).split('\t');
      onEvent(kind, fields);
    } else {
      onTool(line);
    }
  } catch {
    // Never lose a line to a rendering bug.
    toLog(line);
    toConsole(line);
  }
});
rl.on('close', () => {
  clearStatus();
  try {
    fs.closeSync(logFd);
  } catch {
    /* already closed */
  }
});
