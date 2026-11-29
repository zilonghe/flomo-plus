import { spawn, spawnSync } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { cp, lstat, mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';

process.chdir(fileURLToPath(new URL('..', import.meta.url)));

class PreflightError extends Error {}
const core = ['ai-ux-perf', 'joplin-import', 'p0-core-regression', 's3-backup-obsidian', 'writing-style'];
const env = { ...process.env };

function run(file, args, { cwd, capture = false } = {}) {
  const result = spawnSync(file, args, { cwd, env, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    stdio: capture ? ['ignore', 'pipe', 'inherit'] : 'inherit' });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${file} ${args.join(' ')}: ${result.signal ?? `exit ${result.status}`}`);
  return result.stdout;
}

function available(file, args) {
  return spawnSync(file, args, { env, stdio: 'ignore' }).status === 0;
}

async function assertNoProject() {
  const exists = await lstat('ios/Weiji.xcodeproj').then(() => true, error => {
    if (error.code === 'ENOENT') return false;
    throw error;
  });
  if (exists) throw new Error('ios/Weiji.xcodeproj must not exist in the repository');
}

async function chromePreflight() {
  const configured = env.WEIJI_TEST_CHROME;
  const path = (env.PATH ?? '').split(delimiter).filter(Boolean);
  const chrome = configured || ['chromium', 'chromium-browser', 'google-chrome', 'chrome-headless-shell']
    .flatMap(name => path.map(dir => join(dir, name))).find(existsSync);
  if (!chrome) throw new PreflightError('Set WEIJI_TEST_CHROME to a Chromium executable');
  const profile = await mkdtemp(join(tmpdir(), 'weiji-verify-chrome-'));
  try {
    // Pass along LD_LIBRARY_PATH (if needed by the local Chromium build) to both the probe and tests.
    const args = ['--headless', '--disable-gpu', '--disable-dev-shm-usage', '--no-first-run',
      ...(process.getuid?.() === 0 ? ['--no-sandbox'] : []), '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'];
    const child = spawn(chrome, args, { env, stdio: ['ignore', 'ignore', 'pipe'] });
    let error = '';
    let exited = false;
    const closed = new Promise(resolve => child.once('close', () => { exited = true; resolve(); }));
    child.once('error', failure => { error = failure.message; });
    child.stderr.on('data', chunk => { error = (error + chunk).slice(-2000); });
    try {
      for (let i = 0; i < 100 && !exited; i++) {
        const [port] = (await readFile(join(profile, 'DevToolsActivePort'), 'utf8').catch(() => '')).split('\n');
        if (/^\d+$/.test(port)) {
          const version = await fetch(`http://127.0.0.1:${port}/json/version`, { signal: AbortSignal.timeout(500) })
            .then(response => response.ok ? response.json() : null).catch(() => null);
          if (version?.Browser && version.webSocketDebuggerUrl) {
            env.WEIJI_TEST_CHROME = chrome;
            return;
          }
        }
        await delay(50);
      }
      throw new PreflightError(`Chromium CDP did not start (${chrome}): ${error.trim() || 'no CDP response'}`);
    } finally {
      if (!exited && child.pid) {
        child.kill();
        const force = setTimeout(() => child.kill('SIGKILL'), 2000);
        await closed;
        clearTimeout(force);
      }
    }
  } finally {
    await rm(profile, { recursive: true, force: true, maxRetries: 3 });
  }
}

async function web() {
  if (!available(process.execPath, ['--experimental-sqlite', '-e', "import('node:sqlite')"])) {
    throw new PreflightError('node:sqlite unavailable');
  }
  const suites = readdirSync('test', { withFileTypes: true })
    .filter(entry => entry.isFile() && entry.name.endsWith('.test.mjs')).map(entry => entry.name).sort();
  const missing = core.filter(name => !suites.includes(`${name}.test.mjs`));
  if (missing.length) throw new Error(`Missing required test suites: ${missing.join(', ')}`);
  await chromePreflight();
  run('npm', ['run', 'build']);
  const tap = spawnSync(process.execPath, ['--experimental-sqlite', '--test', '--test-reporter=tap', ...suites.map(name => `test/${name}`)],
    { env, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024, stdio: ['ignore', 'pipe', 'inherit'] });
  process.stdout.write(tap.stdout ?? '');
  const count = key => {
    const matches = [...(tap.stdout ?? '').matchAll(new RegExp(`^# ${key} (\\d+)$`, 'gm'))];
    return matches.length === 1 ? Number(matches[0][1]) : NaN;
  };
  const total = count('tests'), pass = count('pass'), fail = count('fail'), skipped = count('skipped');
  if (tap.error || tap.status !== 0 || !(total > 0) || total !== pass || fail !== 0 || skipped !== 0) {
    throw new Error('Web test gate requires a successful TAP report with no missing, failed or skipped tests');
  }
  console.log(`[verify] Web: ${suites.length} suites, ${pass}/${total} passed, ${fail} failed, ${skipped} skipped`);
}

async function ios() {
  if (process.platform !== 'darwin' || !available('xcodegen', ['--version']) ||
      !available('xcodebuild', ['-version']) || !available('xcrun', ['--find', 'xcresulttool'])) {
    throw new PreflightError('--ios requires macOS, Xcode and XcodeGen');
  }
  if (!available('xcrun', ['simctl', 'list', 'devices', 'available'])) throw new PreflightError('Simulator toolchain unavailable');
  const simulators = JSON.parse(run('xcrun', ['simctl', 'list', 'devices', 'available', '--json'], { capture: true }));
  if (!Object.values(simulators.devices).flat().some(device => device.name === 'iPhone 17' && device.isAvailable)) {
    throw new PreflightError('An available iPhone 17 Simulator is required');
  }
  const dir = await mkdtemp('/tmp/weiji-verify-ios-');
  const cwd = join(dir, 'ios');
  const result = join(dir, 'WeijiTests.xcresult');
  try {
    await cp('ios', cwd, { recursive: true });
    run('xcodegen', ['generate'], { cwd });
    run('xcodebuild', ['-project', 'Weiji.xcodeproj', '-scheme', 'Weiji', '-destination', 'platform=iOS Simulator,name=iPhone 17',
      '-derivedDataPath', join(dir, 'DerivedData'), '-resultBundlePath', result, 'GENERATE_INFOPLIST_FILE=YES', 'CODE_SIGNING_ALLOWED=NO',
      'test', '-only-testing:WeijiTests'], { cwd });
    const summary = JSON.parse(run('xcrun', ['xcresulttool', 'get', 'test-results', 'summary', '--path', result], { capture: true }));
    const { totalTestCount: total, passedTests: pass, failedTests: fail, skippedTests: skipped } = summary;
    if (!(total > 0) || pass !== total || fail !== 0 || skipped !== 0) throw new Error('Missing, failed or skipped WeijiTests');
    console.log(`[verify] WeijiTests: ${pass}/${total} passed, ${fail} failed, ${skipped} skipped`);
  } finally {
    await rm(dir, { recursive: true, force: true });
    await assertNoProject();
  }
}

async function live(value) {
  const base = new URL(value);
  if (!['https:', 'http:'].includes(base.protocol) || base.username || base.password || base.pathname !== '/' || base.search || base.hash) {
    throw new Error('--live requires an HTTP(S) origin without credentials');
  }
  for (const [path, status, check] of [
    ['/', 200, async response => /text\/html/i.test(response.headers.get('content-type') ?? '') && (await response.text()).includes('微记')],
    ['/api/auth/providers', 200, async response => {
      const data = await response.json();
      return data.authMode === 'oauth' && Array.isArray(data.providers);
    }],
    ['/api/notes', 401, async response => typeof (await response.json()).error === 'string'],
  ]) {
    const response = await fetch(new URL(path, base), { redirect: 'error', signal: AbortSignal.timeout(10_000) });
    if (response.status !== status || !await check(response)) throw new Error(`Live probe failed: GET ${path} (${response.status})`);
  }
  console.log(`[verify] Live: 3 read-only checks passed for ${base.origin}`);
}

try {
  const args = process.argv.slice(2);
  let mode = 'web', liveOrigin, liveOnly = false;
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === '--ios' && mode === 'web') mode = 'ios';
    else if (arg === '--live-only' && !liveOnly) liveOnly = true;
    else if (arg === '--live' && liveOrigin === undefined) liveOrigin = args[++i] ?? '';
    else throw new Error(`Unknown or repeated option: ${arg}`);
  }
  if (liveOrigin === '' || (liveOnly && !liveOrigin) || (mode === 'ios' && liveOnly)) throw new Error('Usage: verify.mjs [--ios] [--live URL [--live-only]]');
  await assertNoProject();
  if (!liveOnly) await (mode === 'ios' ? ios() : web());
  if (liveOrigin) await live(liveOrigin);
} catch (error) {
  console.error(`[verify] ${error.message}`);
  process.exitCode = error instanceof PreflightError ? 2 : 1;
}
