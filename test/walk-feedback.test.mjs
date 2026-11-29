import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import worker from '../dist/server/index.js';
import { applyMigrations } from '../src/auth.js';
import { createSemanticEngine } from '../src/semantic.js';
import { lexicalFallbackRelated, rankNoteIds } from '../src/retrieval.js';

const time = '2026-11-29T00:00:00.000Z';
const uuid = n => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const note = (n, body, bookTitle) => ({ id: uuid(n), body, reading: bookTitle ? { bookTitle } : undefined, createdAt: time, revision: 1, turns: [] });
const [focus, a, b, c, d] = [note(1, 'harbor lantern shell sail ocean'), note(2, 'harbor lantern shell sail #潮汐', '潮汐笔记'),
  note(3, 'harbor lantern shell sail #潮汐'), note(4, 'harbor lantern ocean beacon rainbow'), note(5, 'harbor lantern fog')];
const feedback = '/api/walk/feedback';
const related = id => `/api/notes/${id}/related?limit=3`;

async function fixture(t, file = ':memory:') {
  const db = new DatabaseSync(file);
  t.after(() => db.close());
  await applyMigrations(db);
  const DB = {
    prepare(sql) {
      const s = db.prepare(sql);
      return { bind: (...args) => {
        const read = () => ({ results: s.all(...args) });
        return { read, all: async () => read(), first: async () => s.get(...args) ?? null, run: async () => ({ meta: s.run(...args) }) };
      } };
    },
    async batch(stmts) {
      db.exec('BEGIN');
      try { const results = stmts.map(s => s.read()); db.exec('COMMIT'); return results; }
      catch (e) { db.exec('ROLLBACK'); throw e; }
    },
  };
  const env = { DB };
  const put = (row, account = 'A') => db.prepare('INSERT INTO journal_notes VALUES (?, ?, 1, ?)').run(account, row.id, JSON.stringify(row));
  const api = (path, body, { account = 'A', method = body ? 'POST' : 'GET', headers = {} } = {}) => worker.fetch(new Request('https://weiji.test' + path, {
    method, headers: { 'oai-authenticated-user-id': account, Origin: 'https://weiji.test', 'Content-Type': 'application/json', ...headers },
    body: body && JSON.stringify(body),
  }), env);
  return { db, DB, env, put, api };
}

async function json(promise, status = 200) {
  const response = await promise;
  const data = await response.json();
  assert.equal(response.status, status, JSON.stringify(data));
  return data;
}
const ids = result => result.related.map(item => item.id);

test('walk_feedback_hybrid_repulsion', async t => {
  const { db, env, put, api } = await fixture(t);
  [focus, a, b, c, d].forEach(row => put(row));
  env.SEMANTIC = createSemanticEngine({ database: db, env: { EMBEDDING_PROVIDER: 'hash-test' } });
  await env.SEMANTIC.syncAccount('A', { waitForEmbeddings: true });
  const before = await json(api(related(focus.id)));
  assert.equal(before.mode, 'hybrid');
  assert.ok(ids(before).indexOf(b.id) < ids(before).indexOf(c.id), ids(before).join());
  await json(api(feedback, { kind: 'note', target: a.id }));
  const after = await json(api(related(focus.id)));
  assert.ok(!ids(after).includes(a.id));
  assert.equal(ids(after)[0], c.id);
  const removed = await json(api('/api/notes', { id: a.id, expectedRevision: 1, delete: true }));
  assert.equal(removed.deleted.id, a.id);
  const tombstone = await json(api(related(focus.id)));
  assert.equal(tombstone.related.find(x => x.id === b.id).score, before.related.find(x => x.id === b.id).score);

  // Negative shares no query tokens; matches has no candidate token row either. Both sides use the full token view.
  const meta = new Map([[focus.id, { tags: ['x'] }], [b.id, { tags: ['x'] }], [c.id, { tags: ['x'] }]]);
  const vectors = new Map([[b.id, { vector: [1, 0] }], [c.id, { vector: [0.9, 0.2] }]]);
  const opts = { focusId: focus.id, queryTokens: ['query'], vector: [1, 0], vectors, matches: new Map(),
    allTokens: new Map([[b.id, ['unmatched', 'lexical']], [c.id, ['unrelated']]]) };
  assert.equal(rankNoteIds(meta, opts)[0].id, b.id);
  assert.equal(rankNoteIds(meta, { ...opts, walkFeedback: { negativeNotes: [{ id: a.id, tokens: ['unmatched', 'lexical'], tags: ['x'] }] } })[0].id, c.id);

  const pool = Array.from({ length: 101 }, (_, i) => uuid(100 + i));
  const poolMeta = new Map(pool.map(id => [id, { tags: [], createdAt: time }]));
  const poolOptions = { focusId: focus.id, queryTokens: [], matches: new Map(), vector: [1, 0],
    vectors: new Map(pool.map((id, i) => [id, { vector: i < 99 ? [1, 0] : [0.8, 0.6] }])) };
  const basePool = rankNoteIds(poolMeta, { ...poolOptions, limit: 101 });
  assert.deepEqual(basePool.slice(99).map(x => x.id), pool.slice(99));
  const reRanked = rankNoteIds(poolMeta, { ...poolOptions, limit: 3, walkFeedback: { negativeNotes: [{ vector: [1, 0] }] } });
  assert.deepEqual(reRanked.map(x => x.id), [pool[99], pool[0], pool[1]], 'rank 101 must not bypass repulsion');
  assert.ok(reRanked[0].score < basePool[99].score, 'rank 100 still gets penalized');

  const mixed = 'mixed';
  const [query, near, healthy, negative] = [note(20, 'querytoken'), note(21, 'sharedtoken shadowtoken'),
    note(22, 'neighbortoken'), note(23, 'sharedtoken shadowtoken pendingtoken')];
  const pendingEmbedding = Promise.withResolvers();
  const mixedEngine = env.SEMANTIC = createSemanticEngine({ database: db, embedder: {
    provider: 'test', model: 'mixed-fixture', dims: 2,
    async embed(texts) {
      if (texts.includes(negative.body)) await pendingEmbedding.promise;
      return texts.map(text => text === healthy.body ? [0.98, 0.2] : [1, 0]);
    },
  } });
  try {
    for (const row of [query, near, healthy]) put(row, mixed);
    await mixedEngine.syncAccount(mixed, { waitForEmbeddings: true });
    put(negative, mixed);
    await mixedEngine.onNotesChanged(mixed, { upserts: [negative] });
    const mixedApi = (path, body) => json(api(path, body, { account: mixed }));
    const mixedBefore = await mixedApi(related(query.id));
    assert.equal(mixedBefore.mode, 'hybrid');
    assert.equal(mixedBefore.indexed, 3);
    assert.deepEqual(ids(mixedBefore), [near.id, healthy.id]);
    await mixedApi(feedback, { kind: 'note', target: negative.id });
    const mixedAfter = await mixedApi(related(query.id));
    assert.deepEqual(ids(mixedAfter), [healthy.id, near.id], 'hot FTS must score against tokens outside the focus query');
    assert.ok(mixedAfter.related[1].score < mixedBefore.related[0].score);
  } finally {
    pendingEmbedding.resolve();
    await mixedEngine.syncAccount(mixed, { waitForEmbeddings: true });
  }

  const bench = 'performance';
  for (let i = 10; i < 1010; i++) put(note(i, `harbor benchmark token${i}`), bench);
  const engine = createSemanticEngine({ database: db, embedder: {
    provider: 'test', model: '512-fixture', dims: 512,
    async embed(texts) { return texts.map(text => Array.from({ length: 512 }, (_, j) => j === 0 ? 1 : Math.sin(text.length * 897 + (Number(text.match(/\d+$/)?.[0]) + 1) * (j + 1)))); },
  } });
  await engine.syncAccount(bench, { waitForEmbeddings: true });
  const options = { walkFeedback: { excludedNoteIds: Array.from({ length: 200 }, (_, i) => uuid(810 + i)) } };
  await engine.getRelatedNotes(bench, uuid(10), 3, options);
  const start = performance.now();
  const result = await engine.getRelatedNotes(bench, uuid(10), 3, options);
  const elapsed = performance.now() - start;
  t.diagnostic(`1,000 notes × 200 negatives × 512 dimensions: ${elapsed.toFixed(1)} ms`);
  assert.equal(result.indexed, 1000);
  assert.equal(result.related.length, 3);
  assert.ok(elapsed < 200, `${elapsed} ms`);
});

test('walk_feedback_lexical_fallback', async t => {
  const { db, env, put, api } = await fixture(t);
  [focus, a, b, c, d].forEach(row => put(row));
  const opts = { walkFeedback: { excludedNoteIds: [a.id] } };
  assert.equal(lexicalFallbackRelated(focus, [a, b, c, d], 3)[0].id, b.id);
  const expected = lexicalFallbackRelated(focus, [a, b, c, d], 3, opts).map(x => x.id);
  assert.equal(expected[0], c.id);
  assert.ok(!expected.includes(a.id));
  await json(api(feedback, { kind: 'note', target: a.id }));
  assert.deepEqual(ids(await json(api(related(focus.id)))), expected);
  env.SEMANTIC = createSemanticEngine({ database: db, env: { EMBEDDING_PROVIDER: 'disabled' } });
  assert.deepEqual(ids(await json(api(related(focus.id)))), expected);
});

test('walk_feedback_atomic_cap_and_replace', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'walk-sqlite-'));
  const file = join(dir, 'notes.db');
  const { db, DB, put, api } = await fixture(t, file);
  t.after(() => rm(dir, { recursive: true, force: true }));
  put(a); put(b); put(c, 'B');
  const A = (kind, target, options) => api(feedback, { kind, target, ...options });
  const foreign = (await json(api(feedback, { kind: 'note', target: c.id }, { account: 'B' }))).item;
  const original = (await json(A('note', a.id, { focusNoteId: focus.id }))).item;
  assert.equal(original.label, a.body);
  const seed = db.prepare("INSERT INTO walk_feedback VALUES ('A', ?, 'tag', ?, ?, NULL, ?)");
  for (let i = 0; i < 198; i++) seed.run(uuid(3000 + i), 'tag' + i, '#tag' + i, time);
  const rows = () => db.prepare("SELECT * FROM walk_feedback WHERE account='A' ORDER BY id").all().map(x => ({ ...x }));
  assert.equal(rows().length, 199);
  const results = await Promise.all([A('tag', '#extra1'), A('tag', 'extra2')]);
  assert.deepEqual(results.map(x => x.status).sort(), [200, 400]);
  assert.equal(rows().length, 200);
  const duplicate = await json(A('note', a.id));
  assert.equal(duplicate.created, false);
  assert.equal(duplicate.item.id, original.id);
  assert.equal(duplicate.item.focusNoteId, focus.id);
  const untouched = rows();
  for (const replaceId of [foreign.id, uuid(9999), uuid(3000)]) {
    await json(A('tag', 'invalidsource', { replaceId }), 400);
    assert.deepEqual(rows(), untouched);
  }
  await json(A('note', b.id, { replaceId: original.id }), 400);
  assert.deepEqual(rows(), untouched);
  const upgraded = await json(A('book', '  雜記  ', { replaceId: original.id }));
  assert.equal(upgraded.item.target, '雜記');
  assert.equal(upgraded.created, true);
  assert.equal(upgraded.replacedId, original.id);
  assert.equal(rows().length, 200);
  assert.ok(!rows().some(x => x.id === original.id));
  await json(api(`${feedback}/${upgraded.item.id}`, null, { method: 'DELETE' }));
  const temporary = (await json(A('note', b.id))).item;
  const merged = await json(A('tag', '#tag0', { replaceId: temporary.id }));
  assert.deepEqual([merged.created, merged.item.id, merged.replacedId], [false, uuid(3000), temporary.id]);
  assert.equal(rows().length, 199);
  const tombstoneRule = (await json(A('note', a.id))).item;
  db.prepare("UPDATE journal_notes SET payload = NULL WHERE account='A' AND id = ?").run(a.id);
  const beforeFailure = rows();
  await json(A('note', a.id), 404);
  assert.deepEqual(rows(), beforeFailure);
  const [unsaved, undeleted] = await DB.batch([
    DB.prepare(`INSERT INTO walk_feedback SELECT * FROM walk_feedback WHERE 0
      ON CONFLICT(account,kind,target) DO UPDATE SET label=excluded.label RETURNING id`).bind(),
    DB.prepare(`DELETE FROM walk_feedback WHERE account='A' AND id=? AND kind='note' AND changes()=1 RETURNING id`).bind(tombstoneRule.id),
  ]);
  assert.deepEqual([unsaved.results, undeleted.results], [[], []]);
  assert.deepEqual(rows(), beforeFailure);
  for (const [kind, target] of [['unknown', 'x'], ['book', ' '], ['tag', 'a//b'], ['tag', '#123']]) await json(A(kind, target), 400);
  await json(api(feedback, { kind: 'tag', target: 'x' }, { headers: { Origin: 'https://other.test' } }), 403);
  await json(api(feedback, undefined, { headers: { 'X-Journal-Account': 'B' } }), 403);
  await json(api(`${feedback}/${foreign.id}`, null, { method: 'DELETE' }), 404);
  assert.deepEqual(rows(), beforeFailure);
  assert.deepEqual((await json(api(feedback, undefined, { account: 'B' }))).items, [foreign]);
  assert.deepEqual((await json(api('/api/session'))).walkFeedback, (await json(api(feedback))).items);
  const migrated = JSON.parse(execFileSync(process.execPath, ['scripts/admin.mjs', 'migrate-account', '--from', 'A', '--to', 'C'],
    { encoding: 'utf8', env: { ...process.env, SQLITE_PATH: file } }));
  assert.equal(migrated.walk_feedback, 200);
  assert.equal(rows().length, 0);
  assert.equal(db.prepare("SELECT COUNT(*) AS n FROM walk_feedback WHERE account='C'").get().n, 200);
  assert.deepEqual(await json(api(feedback, null, { method: 'DELETE', account: 'C' })), { cleared: 200 });
  assert.deepEqual((await json(api(feedback, undefined, { account: 'B' }))).items, [foreign]);
});

test('walk_feedback_ai_isolation', async t => {
  const { env, put, api } = await fixture(t);
  const sources = [note(11, 'harbor lantern note markerone'), note(12, 'harbor lantern note markertwo #工作/待办'),
    note(13, 'harbor lantern note markerthree #工作/日报'), note(14, 'harbor lantern note markerfour', '杂记')];
  [focus, ...sources, d].forEach(x => put(x));
  Object.assign(env, { OPENAI_BASE_URL: 'https://model.test/v1', OPENAI_API_KEY: 'test-key', OPENAI_MODEL: 'test' });
  const prompts = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    assert.equal(new URL(url).hostname, 'model.test');
    prompts.push(JSON.parse(init.body).messages.map(x => x.content).join('\n'));
    return Response.json({ choices: [{ message: { content: '回答。' } }] });
  });
  for (const [kind, target] of [['note', sources[0].id], ['tag', '#工作'], ['book', '杂记']]) await json(api(feedback, { kind, target }));
  assert.deepEqual(ids(await json(api(related(focus.id)))), [d.id]);
  await json(api('/api/ai', { provider: 'codex', noteId: focus.id, note: focus.body, history: [{ role: 'user', text: 'harbor lantern' }], includeRelated: true }));
  await json(api('/api/ai/chat', { provider: 'codex', message: 'harbor lantern', useAllNotes: true }));
  assert.equal(prompts.length, 2);
  for (const prompt of prompts) for (const marker of ['markerone', 'markertwo', 'markerthree', 'markerfour']) assert.ok(prompt.includes(marker), `${marker} missing: ${prompt}`);
});

async function until(fn, why) {
  for (let i = 0; i < 240; i++) {
    const result = await fn();
    if (result) return result;
    await delay(20);
  }
  assert.fail(`Timed out: ${why}`);
}

async function webFixture(t, options = {}) {
  const { api, put } = await fixture(t);
  for (const account of ['A', 'B']) for (const item of options.notes ?? [focus, a, b, c, d]) put(item, account);
  const fixtureState = { account: 'A', sessionField: true, old: false, feedbackGets: 0, relatedGets: 0, writes: [], hooks: new Map() };
  const server = createServer(async (req, res) => {
    const key = (req.method || 'GET') + ' ' + req.url;
    try {
      const account = fixtureState.account;
      const headers = Object.fromEntries(Object.entries(req.headers).filter(([key]) => !['host', 'content-length', 'content-type', 'origin'].includes(key)));
      const body = req.method === 'POST' ? JSON.parse(await Array.fromAsync(req).then(chunks => Buffer.concat(chunks))) : undefined;
      if (req.url === feedback && req.method === 'GET') fixtureState.feedbackGets++;
      if (req.url.match(/\/related\?/)) fixtureState.relatedGets++;
      if (req.url.startsWith(feedback) && req.method !== 'GET') fixtureState.writes.push({ method: req.method, url: req.url, body, account });
      let response = fixtureState.old && req.url === feedback ? Response.json({ error: '此操作不可用' }, { status: 404 })
        : fixtureState.writeError && key === 'POST ' + feedback ? Response.json({ error: fixtureState.writeError }, { status: 400 })
        : fixtureState.deleteError && key.startsWith('DELETE ' + feedback) ? Response.json({ error: fixtureState.deleteError }, { status: 500 })
        : await api(req.url, body, { account, method: req.method, headers });
      if (req.url === '/api/session' && !fixtureState.sessionField) {
        const { walkFeedback, ...rest } = await response.json();
        response = Response.json(rest);
      }
      const hook = fixtureState.hooks.get(key);
      if (hook) {
        fixtureState.hooks.delete(key);
        response = await hook(response);
      }
      res.writeHead(response.status, Object.fromEntries(response.headers)).end(Buffer.from(await response.arrayBuffer()));
    } catch (error) {
      res.writeHead(500).end(error.message);
    }
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => { server.closeAllConnections(); server.close(resolve); }));
  const url = `http://127.0.0.1:${server.address().port}/`;
  function hold(method, path, replace) {
    const started = Promise.withResolvers(), finished = Promise.withResolvers(), sent = Promise.withResolvers();
    fixtureState.hooks.set(`${method} ${path}`, async response => {
      started.resolve();
      await finished.promise;
      sent.resolve();
      return replace ? replace(response) : response;
    });
    return { started: started.promise, release: finished.resolve, sent: sent.promise };
  }
  return { state: fixtureState, url, hold, api };
}

async function chromium(t, url, { width = 1280, height = 800, touch = false, ignoreAbort = false } = {}) {
  const dir = await mkdtemp(join(tmpdir(), 'walk-cdp-'));
  const browser = process.env.WEIJI_TEST_CHROME;
  assert.ok(browser, 'WEIJI_TEST_CHROME must be set by verify');
  const child = spawn(browser, ['--headless', '--disable-gpu', '--disable-dev-shm-usage', '--no-first-run',
    ...(!touch ? ['--blink-settings=primaryPointerType=4,availablePointerTypes=4,primaryHoverType=2,availableHoverTypes=2'] : []),
    ...(process.getuid?.() === 0 ? ['--no-sandbox'] : []), '--remote-debugging-port=0', '--user-data-dir=' + dir, 'about:blank'], { stdio: 'ignore' });
  let ws;
  t.after(async () => {
    ws?.close();
    if (child.exitCode === null && child.signalCode === null) { const exited = once(child, 'exit'); child.kill(); await exited; }
    await rm(dir, { recursive: true, force: true, maxRetries: 3 });
  });
  const port = await until(async () => (await readFile(join(dir, 'DevToolsActivePort'), 'utf8').catch(() => '')).split('\n')[0], 'CDP port');
  const [page] = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
  ws = new WebSocket(page.webSocketDebuggerUrl);
  await once(ws, 'open');
  let seq = 0;
  const pending = new Map();
  ws.addEventListener('message', ({ data }) => {
    const packet = JSON.parse(data);
    const call = pending.get(packet.id);
    if (!call) return;
    pending.delete(packet.id);
    if (packet.error) call.reject(new Error(JSON.stringify(packet.error)));
    else call.resolve(packet.result);
  });
  function send(method, params = {}) {
    const call = Promise.withResolvers(), id = ++seq;
    pending.set(id, call);
    ws.send(JSON.stringify({ method, params, id }));
    return call.promise;
  }
  const evaluate = async expression => {
    const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (exceptionDetails) throw new Error(result.description ?? exceptionDetails.text);
    return result.value;
  };
  await send('Page.enable');
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
  if (touch) await send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 1 });
  if (ignoreAbort) await send('Page.addScriptToEvaluateOnNewDocument', { source: `{
    const fetchRequest = window.fetch.bind(window);
    window.lateRelated = 0;
    window.feedbackReads = 0;
    window.feedbackResponses = 0;
    window.feedbackBodies = 0;
    window.fetch = async (path, opts) => {
      if (typeof path !== 'string') return fetchRequest(path, opts);
      const related = path.includes('/related?'), feedback = path === '/api/walk/feedback';
      const response = await fetchRequest(path, related || feedback ? { ...opts, signal: undefined } : opts);
      if (related && opts.signal.aborted) window.lateRelated++;
      if (feedback) window.feedbackResponses++;
      if (feedback) {
        const read = response.json.bind(response);
        response.json = async () => {
          const data = await read();
          window.feedbackBodies++;
          if (opts.method === 'GET') window.feedbackReads++;
          return data;
        };
      }
      return response;
    };
  }` });
  const navigate = () => send('Page.navigate', { url });
  const ready = () => until(() => evaluate(`document.querySelector('#sync-state')?.dataset.status === 'ok'`), 'notes ready');
  await navigate();
  await ready();
  const has = sel => evaluate(`Boolean([...document.querySelectorAll(${JSON.stringify(sel)})].find(n => n.getClientRects().length))`);
  const show = sel => until(() => has(sel), 'visible ' + sel);
  const xclick = async (sel, edge = false) => {
    await show(sel);
    const point = await until(() => evaluate(`(() => {
      const n = [...document.querySelectorAll(${JSON.stringify(sel)})].find(n => n.getClientRects().length);
      n.scrollIntoView({ block: 'nearest' });
      const r = n.getBoundingClientRect();
      const x = Math.floor(${edge} ? r.right - 2 : r.x + r.width / 2), y = Math.floor(r.y + r.height / 2);
      return n.contains(document.elementFromPoint(x,y)) && { x, y };
    })()`), `hit at real coordinates: ${sel}`);
    const { x, y } = point;
    if (touch) {
      await send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [{ x, y }] });
      await send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    } else {
      await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', clickCount: 1 });
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', clickCount: 1 });
    }
  };
  const action = name => `[data-action="${name}"]`;
  const go = name => xclick(action(name));
  return { evaluate, send, navigate, ready, has, show, xclick, go };
}

const dismiss = id => `.related-dismiss[data-note-id="${id}"]`;
const current = page => page.evaluate('document.querySelector("#detail-body").dataset.noteId');
const back = page => page.go('reader-back');
const openNote = (page, id) => page.evaluate(`document.querySelector('#feed [data-open-note="${id}"]').click()`);
const list = page => page.evaluate(`[...document.querySelectorAll('#reader-related-list [data-open-note]')].map(n=>n.dataset.openNote)`);
const bar = '#walk-feedback-undo';
const showNotice = (page, text) => until(() => page.evaluate(`!document.querySelector('${bar}').hidden && document.querySelector('${bar} [role=status]').textContent.includes(${JSON.stringify(text)})`), text);
async function settings(page) {
  if (!await page.has('#notes-topbar [data-action="open-settings"]')) await page.go('open-sidebar');
  await page.go('open-settings');
  await page.xclick('[data-pane="data"]');
}
const closeSettings = page => page.xclick('[data-close="settings-dialog"]');
const ruleCount = "document.querySelectorAll('#walk-feedback-list li').length";

test('walk_feedback_web_e2e_and_race', { timeout: 45_000 }, async t => {
  const web = await webFixture(t);
  const page = await chromium(t, web.url, { ignoreAbort: true });
  assert.equal(web.state.feedbackGets, 0);
  const slowGet = web.hold('GET', feedback);
  await settings(page);
  await slowGet.started;
  await closeSettings(page);
  await openNote(page, focus.id);
  await page.show(dismiss(b.id));
  await page.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: 0, y: 0 });
  assert.equal(await page.evaluate(`matchMedia('(hover: hover) and (pointer: fine)').matches`), true);
  assert.equal(await page.evaluate(`getComputedStyle(document.querySelector('${dismiss(b.id)}')).opacity`), '0');
  assert.equal((await list(page)).length, 3);

  const slowRelated = web.hold('GET', related(focus.id), () => Response.json({ related: [{ id: a.id, sharedTags: [] }] }));
  await page.xclick(dismiss(b.id), true);
  await slowRelated.started;
  await showNotice(page, '已减少此类联想');
  await page.evaluate(`document.querySelector('${dismiss(a.id)}').focus()`);
  await page.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', code: 'Enter', text: '\r', windowsVirtualKeyCode: 13 });
  await page.send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 });
  await until(() => web.state.writes.length === 2, 'keyboard POST');
  await until(() => web.state.relatedGets >= 3, 'new ranking requested');
  await page.show(dismiss(c.id));
  assert.equal(await page.evaluate(`document.activeElement.closest('#note-dialog') !== null`), true);
  slowRelated.release();
  await slowRelated.sent;
  await until(() => page.evaluate('window.lateRelated > 0'), 'late related delivered despite abort');
  assert.ok((await list(page)).includes(c.id));
  assert.ok(!(await list(page)).includes(a.id));
  slowGet.release();
  await slowGet.sent;
  await until(() => page.evaluate('window.feedbackReads === 1'), 'held preferences delivered');
  assert.match(await page.evaluate(`document.querySelector('#walk-feedback-heading').textContent`), /2$/);
  assert.equal(await page.evaluate(`document.querySelectorAll('#walk-feedback-list li').length`), 2);

  const upgrade = `${bar} [data-action="upgrade-walk-feedback"]`;
  const undo = `${bar} [data-action="undo-walk-feedback"]`;
  await page.xclick(upgrade, true);
  await showNotice(page, '已屏蔽');
  await page.xclick(undo, true);
  await page.show(dismiss(a.id));
  let rules = (await json(web.api(feedback))).items;
  assert.deepEqual(rules.map(rule => rule.target), [b.id]);
  await json(web.api(feedback, { kind: 'book', target: '潮汐笔记' }));
  await page.xclick(dismiss(a.id), true);
  await page.xclick(upgrade, true);
  await showNotice(page, '已合并至既有');
  assert.equal(await page.has(undo), false);
  rules = (await json(web.api(feedback))).items;
  assert.ok(rules.some(rule => rule.kind === 'book'));
  assert.ok(!rules.some(rule => rule.target === a.id));

  // Another device already hid c while the ranking was on screen.
  await page.show(dismiss(c.id));
  const existing = (await json(web.api(feedback, { kind: 'note', target: c.id }))).item;
  await page.xclick(dismiss(c.id), true);
  await showNotice(page, '已在漫步偏好中');
  assert.equal(await page.has(upgrade), false);
  assert.equal(await page.has(undo), false);
  assert.ok((await json(web.api(feedback))).items.some(rule => rule.id === existing.id));

  // Release both responses into the original document after account invalidation, not after navigation.
  await back(page);
  const oldRead = web.hold('GET', feedback);
  await settings(page);
  await oldRead.started;
  await closeSettings(page);
  await openNote(page, focus.id);
  const oldWrite = web.hold('POST', feedback);
  await page.xclick(dismiss(d.id), true);
  await oldWrite.started;
  const responses = await page.evaluate('window.feedbackResponses');
  web.state.account = 'B';
  await page.evaluate(`import('/ux-helpers.js').then(m => { const event = JSON.stringify({type:'session',userId:'B'}); localStorage.setItem(m.weijiAuthEvent,event); window.dispatchEvent(new StorageEvent('storage',{key:m.weijiAuthEvent,newValue:event})); })`);
  await until(async () => !await page.has('#note-dialog[open]'), 'A reader reset');
  oldRead.release();
  oldWrite.release();
  await until(() => page.evaluate(`window.feedbackResponses === ${responses + 2}`), 'A read and write reach the original document');
  assert.equal(await page.evaluate(ruleCount), 0);
  assert.equal(await page.has(bar), false);
  await page.navigate();
  await until(() => page.evaluate(`document.querySelector('meta[name="weiji-user-id"]')?.content === 'B'`), 'account B');
  await page.ready();
  assert.equal(await page.evaluate(ruleCount), 0);
  assert.deepEqual((await json(web.api(feedback, undefined, { account: 'B' }))).items, []);

  web.state.sessionField = false;
  web.state.old = true;
  await page.navigate();
  await page.ready();
  await openNote(page, focus.id);
  await page.show('#reader-related-list [data-open-note]');
  assert.equal(await page.has('.related-dismiss'), false);
  await back(page);
  await settings(page);
  await until(() => page.evaluate(`document.querySelector('#walk-feedback-status').textContent.includes('不支持')`), 'old server');
  assert.equal(await page.has('[data-action="clear-walk-feedback"]'), false);
});

test('walk_feedback_web_shuffle', { timeout: 25_000 }, async t => {
  const tagged = note(31, 'harbor lantern #工作/待办'), booked = note(32, 'harbor lantern 读书', '杂记');
  const web = await webFixture(t, { notes: [focus, a, tagged, booked, d] });
  for (const [kind, target] of [['note', a.id], ['tag', '工作'], ['book', '杂记']]) await json(web.api(feedback, { kind, target }));
  const page = await chromium(t, web.url, { width: 375, height: 812, touch: true, ignoreAbort: true });
  const slowGet = web.hold('GET', feedback);
  await settings(page);
  await slowGet.started;
  await closeSettings(page);
  await page.go('open-random-walk');
  for (let i = 0; i < 6; i++) {
    assert.ok([focus.id, d.id].includes(await current(page)));
    const before = await current(page);
    await page.go('reader-shuffle');
    assert.notEqual(await current(page), before);
  }
  const active = await current(page);
  const other = active === focus.id ? d.id : focus.id;
  await page.xclick(dismiss(other), true);
  await showNotice(page, '已减少此类联想');
  slowGet.release();
  await slowGet.sent;
  await until(() => page.evaluate('window.feedbackReads === 1'), 'old preferences delivered before shuffle');
  await page.go('reader-shuffle');
  await showNotice(page, '没有可随机阅读的笔记');
  assert.equal(await current(page), active);
  assert.equal(await page.evaluate(`(() => { const n = document.querySelector('${bar}'), r=n.getBoundingClientRect(); return n.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2)) && n.closest('dialog').matches(':modal') })()`), true);
  await back(page);
  for (let i = 0; i < 7 && await page.has('#note-dialog[open]'); i++) await back(page);
  await json(web.api(feedback, { kind: 'note', target: active }));
  await page.navigate();
  await page.ready();
  await page.go('open-random-walk');
  assert.equal(await page.has('#note-dialog[open]'), false);
  assert.match(await page.evaluate(`document.querySelector('#toast').textContent`), /没有可随机阅读/);
});

test('walk_feedback_web_shuffle_ignores_superseded_reads', { timeout: 30_000 }, async t => {
  const web = await webFixture(t, { notes: [a] });
  const page = await chromium(t, web.url, { ignoreAbort: true });
  for (const status of [200, 404, 500]) {
    await json(web.api(feedback, undefined, { method: 'DELETE' }));
    await page.navigate();
    await page.ready();
    const old = web.hold('GET', feedback, response => status === 200 ? response : Response.json({ error: `old ${status}` }, { status }));
    await settings(page);
    await old.started;
    await closeSettings(page);
    await json(web.api(feedback, { kind: 'note', target: a.id }));
    await settings(page);
    await until(() => page.evaluate(`${ruleCount} === 1`), 'latest GET installs the other device’s rule');
    old.release();
    await until(() => page.evaluate('window.feedbackReads === 2'), `older ${status} body arrived`);
    assert.equal(await page.evaluate(ruleCount), 1);
    assert.equal(await page.has('#walk-feedback-status'), false);
    assert.equal(await page.has('[data-action="clear-walk-feedback"]'), true);
    await closeSettings(page);
    await page.go('open-random-walk');
    assert.equal(await page.has('#note-dialog[open]'), false);
    assert.match(await page.evaluate("document.querySelector('#toast').textContent"), /没有可随机阅读/);
  }
});

test('walk_feedback_web_receipts_keep_their_reader_visit', { timeout: 30_000 }, async t => {
  const web = await webFixture(t);
  const page = await chromium(t, web.url, { ignoreAbort: true });
  for (const transition of ['pivot', 'reopen', 'failure-after-reopen', 'failure-after-close']) {
    await json(web.api(feedback, undefined, { method: 'DELETE' }));
    await page.navigate();
    await page.ready();
    await openNote(page, focus.id);
    const failed = transition.startsWith('failure');
    web.state.writeError = failed ? '反馈写入失败' : '';
    const held = web.hold('POST', feedback);
    await page.xclick(dismiss(a.id), true);
    await held.started;
    assert.equal(await page.has(dismiss(a.id)), false, 'pending dismissal is optimistic');
    if (transition === 'pivot') {
      await page.xclick(`#reader-related-list [data-open-note="${c.id}"]`);
      assert.equal(await current(page), c.id);
    } else {
      await back(page);
      assert.equal(await page.has('#note-dialog[open]'), false);
      if (transition !== 'failure-after-close') {
        await openNote(page, focus.id);
        assert.equal(await current(page), focus.id);
      }
    }
    held.release();
    await until(() => page.evaluate('window.feedbackBodies === 1'), 'write response reached the browser');
    if (!failed) await until(() => page.evaluate(`${ruleCount} === 1`), 'account preferences accepted a successful receipt');
    if (transition === 'failure-after-close') await openNote(page, focus.id);
    if (failed) await page.show(dismiss(a.id));
    assert.equal(await page.has(bar), false, `${transition}: no old error, undo, or upgrade`);
    assert.equal(await page.has('#toast'), false, `${transition}: no old reader error on home`);
    assert.equal(await page.evaluate(ruleCount), failed ? 0 : 1);
    assert.deepEqual((await json(web.api(feedback))).items.map(rule => rule.target), failed ? [] : [a.id]);
  }

  web.state.writeError = '';
  await page.xclick(dismiss(a.id), true);
  await showNotice(page, '已减少此类联想');
  await page.xclick(`#reader-related-list [data-open-note="${c.id}"]`);
  assert.equal(await page.has(bar), false, 'even a displayed undo no longer belongs to the next focus');
});

test('walk_feedback_web_settings_restore_when_another_device_already_deleted', { timeout: 30_000 }, async t => {
  const web = await webFixture(t, { notes: [a] });
  const { item: rule } = await json(web.api(feedback, { kind: 'note', target: a.id }));
  const page = await chromium(t, web.url, { width: 375, height: 812, touch: true, ignoreAbort: true });
  const path = `${feedback}/${rule.id}`, restore = `[data-feedback-id="${rule.id}"]`;
  const status = '#walk-feedback-section #walk-feedback-status';
  await settings(page);
  await until(() => page.evaluate('window.feedbackReads === 1'), 'initial settings read');
  assert.equal(await page.evaluate(ruleCount), 1);

  const showFailure = async message => {
    await until(() => page.evaluate(`document.querySelector('${status}').textContent.includes(${JSON.stringify(message)})`), message);
    const visual = await page.evaluate(`(() => {
      const n = document.querySelector('${status}'), r = n.getBoundingClientRect(), dialog = n.closest('#settings-dialog');
      const lum = color => color.match(/[\\d.]+/g).slice(0,3).map(x => x/255).map(x => x<=0.04045?x/12.92:((x+0.055)/1.055)**2.4).reduce((a,x,i)=>a+x*[.2126,.7152,.0722][i],0);
      const fg = lum(getComputedStyle(n).color), bg = lum(getComputedStyle(dialog).backgroundColor);
      return {
        visible: Boolean(!n.hidden && n.closest('[role="status"]') && dialog.matches(':modal')
          && n.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2))),
        contrast: (Math.max(fg,bg)+.05)/(Math.min(fg,bg)+.05),
      };
    })()`);
    assert.equal(visual.visible, true, 'write failure is visible inside the modal top layer');
    assert.ok(visual.contrast >= 7, `write failure contrast ${visual.contrast}`);
    assert.equal(await page.has('#toast'), false);
    assert.equal(await page.evaluate(ruleCount), 1, 'failed write did not remove the local rule');
    assert.deepEqual((await json(web.api(feedback))).items.map(item => item.id), [rule.id]);
  };
  await page.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'light' }] });
  web.state.deleteError = '恢复失败，请稍后重试。';
  await page.xclick(restore, true);
  await showFailure(web.state.deleteError);
  web.state.deleteError = '';
  await page.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'dark' }] });
  await page.send('Network.enable');
  await page.send('Network.setBlockedURLs', { urls: [new URL(path, web.url).href] });
  await page.xclick(restore, true);
  await showFailure('网络连接失败');
  await page.send('Network.setBlockedURLs', { urls: [] });

  await closeSettings(page);
  await page.go('open-random-walk');
  assert.equal(await page.has('#note-dialog[open]'), false, 'the only note is still suppressed');
  await settings(page);
  await until(() => page.evaluate('window.feedbackReads === 2'), 'reopened settings read before other-device delete');
  await json(web.api(path, undefined, { method: 'DELETE' }));
  const staleDelete = web.hold('DELETE', path, response => { assert.equal(response.status, 404); return response; });
  const reconciliation = web.hold('GET', feedback);
  t.after(() => { staleDelete.release(); reconciliation.release(); });
  await page.xclick(restore, true);
  await staleDelete.started;
  staleDelete.release();
  await reconciliation.started;
  assert.equal(await page.evaluate(ruleCount), 0, 'stale rule disappears without waiting for GET');
  assert.match(await page.evaluate("document.querySelector('#walk-feedback-heading').textContent"), / · 0$/);
  assert.equal(await page.has(status), false);
  assert.equal(await page.has('[data-action="clear-walk-feedback"]'), false);
  await closeSettings(page);
  await page.go('open-random-walk');
  await page.show('#note-dialog[open]');
  assert.equal(await current(page), a.id, 'the only note can be read before reconciliation completes');
  reconciliation.release();
  await until(() => page.evaluate('window.feedbackReads === 3'), 'reconciled settings reached the browser');
});

test('walk_feedback_web_settings_errors_stay_visible_at_bottom', { timeout: 30_000 }, async t => {
  const web = await webFixture(t);
  for (let i = 0; i < 30; i++) await json(web.api(feedback, { kind: 'tag', target: `rule_${i}` }));
  const { items } = await json(web.api(feedback));
  assert.equal(items.length, 30);
  const restore = `[data-feedback-id="${items.at(-1).id}"]`;
  const clear = '[data-action="clear-walk-feedback"]';
  const status = '#walk-feedback-status';
  const pane = "document.querySelector('#settings-data-pane')";

  for (const [action, control, path] of [['恢复', restore, `${feedback}/${items.at(-1).id}`], ['清空全部', clear, feedback]]) {
    for (const failure of ['HTTP 500', 'network blocked']) await t.test(`${action}: ${failure}`, async t => {
      const page = await chromium(t, web.url, { width: 375, height: 812, touch: true });
      const network = failure === 'network blocked';
      const message = network ? '网络连接失败，请检查连接后重试。' : `${action}失败，请稍后重试。`;
      await page.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: network ? 'dark' : 'light' }] });
      await settings(page);
      await until(() => page.evaluate(`${ruleCount} === 30`), '30 rules loaded');
      assert.equal(await page.evaluate(`document.querySelector('${status}').parentElement.offsetHeight`), 0, 'no space for a hidden status');
      assert.equal(await page.evaluate(`${pane}.scrollTop`), 0);
      await page.send('Input.dispatchMouseEvent', { type: 'mouseWheel', x: 187, y: 410, deltaX: 0, deltaY: 3000 });
      await until(() => page.evaluate(`${pane}.scrollTop >= ${pane}.scrollHeight - ${pane}.clientHeight - 1`), 'settings scrolled to the bottom');

      const writes = web.state.writes.length;
      if (network) {
        await page.send('Network.enable');
        await page.send('Network.setBlockedURLs', { urls: [new URL(path, web.url).href] });
      } else {
        web.state.deleteError = message;
        t.after(() => { web.state.deleteError = ''; });
      }
      await page.xclick(control);
      await until(() => page.evaluate(`document.querySelector('${status}').textContent === ${JSON.stringify(message)}`), message);
      assert.deepEqual(web.state.writes.slice(writes).map(write => [write.method, write.url]), network ? [] : [['DELETE', path]]);
      assert.deepEqual((await json(web.api(feedback))).items, items, 'all 30 rules remain unchanged');
      assert.equal(await page.evaluate(ruleCount), 30);

      const visual = await page.evaluate(`(() => {
        const n = document.querySelector('${status}'), r = n.getBoundingClientRect();
        const dialog = document.querySelector('#settings-dialog'), pane = ${pane};
        const hit = el => {
          const box = el.getBoundingClientRect();
          return el.contains(document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2));
        };
        const header = dialog.querySelector('.dialog-header');
        return { modal: dialog.matches(':modal'), top: r.top, bottom: r.bottom, hit: hit(n),
          headerBottom: header.getBoundingClientRect().bottom, headerHit: hit(header.querySelector('h2')),
          noOverflow: document.documentElement.scrollWidth === 375 && pane.scrollWidth === pane.clientWidth,
          controlsHit: ['${restore}', '${clear}'].every(sel => hit(pane.querySelector(sel))) };
      })()`);
      assert.ok(visual.modal && visual.top >= 0 && visual.bottom <= 812 && visual.hit, `error is visible in the modal: ${JSON.stringify(visual)}`);
      assert.ok(visual.top >= visual.headerBottom && visual.headerHit && visual.noOverflow && visual.controlsHit, JSON.stringify(visual));
    });
  }
});

test('walk_feedback_web_undo_when_another_device_already_deleted', { timeout: 30_000 }, async t => {
  const web = await webFixture(t, { notes: [focus, a] });
  const page = await chromium(t, web.url, { width: 375, height: 812, touch: true });
  await openNote(page, focus.id);
  await page.xclick(dismiss(a.id), true);
  await showNotice(page, '已减少此类联想');
  const { items: [rule] } = await json(web.api(feedback));
  const path = `${feedback}/${rule.id}`;
  await json(web.api(path, undefined, { method: 'DELETE' }));
  const staleDelete = web.hold('DELETE', path, response => { assert.equal(response.status, 404); return response; });
  const reconciliation = web.hold('GET', feedback);
  t.after(() => { staleDelete.release(); reconciliation.release(); });
  const before = web.state.relatedGets;
  await page.xclick(`${bar} [data-action="undo-walk-feedback"]`, true);
  await staleDelete.started;
  staleDelete.release();
  await reconciliation.started;
  await until(async () => !await page.has(bar), 'stale undo bar clears');
  await page.show(dismiss(a.id));
  assert.ok(web.state.relatedGets > before, 'already-removed rule still invalidates the reader ranking');
  assert.equal(await page.evaluate(ruleCount), 0);
  assert.equal(await current(page), focus.id);
  reconciliation.release();
});

test('walk_feedback_web_settings_and_a11y', { timeout: 30_000 }, async t => {
  const web = await webFixture(t);
  web.state.sessionField = false;
  const first = (await json(web.api(feedback, { kind: 'note', target: a.id }))).item;
  await json(web.api(feedback, { kind: 'note', target: b.id }));
  const page = await chromium(t, web.url, { width: 375, height: 812 });
  const slow = web.hold('GET', feedback);
  await settings(page);
  await slow.started;
  assert.equal(await page.has('[data-action="clear-walk-feedback"]'), false);
  slow.release();
  const restore = `[data-feedback-id="${first.id}"]`;
  await page.show(restore);
  for (const theme of ['light', 'dark']) {
    await page.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: theme }] });
    const ratios = await page.evaluate(`(() => {
      const lum = color => color.match(/[\\d.]+/g).slice(0,3).map(n => n/255).map(n=>n<=0.04045?n/12.92:((n+0.055)/1.055)**2.4).reduce((a,n,i)=>a+n*[.2126,.7152,.0722][i],0);
      const bg = lum(getComputedStyle(document.querySelector('#settings-dialog')).backgroundColor);
      return [...document.querySelectorAll('#walk-feedback-section button:not([hidden]), #walk-feedback-heading')].map(n => {
        const r = n.getBoundingClientRect(), fg = lum(getComputedStyle(n).color);
        return [(Math.max(fg,bg)+.05)/(Math.min(fg,bg)+.05), n.matches('button') ? Math.min(r.width,r.height) : 48];
      });
    })()`);
    assert.ok(ratios.every(([ratio, hit]) => ratio >= 7 && hit >= 48), JSON.stringify(ratios));
  }
  await page.xclick(restore, true);
  await until(async () => (await json(web.api(feedback))).items.length === 1, 'one restored');
  await closeSettings(page);
  await openNote(page, focus.id);
  await page.show(dismiss(a.id));
  for (const theme of ['light', 'dark']) {
    await page.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: theme }] });
    await page.xclick(dismiss(a.id), true);
    await showNotice(page, '已减少此类联想');
    const visuals = await page.evaluate(`(() => {
      const lum = color => color.match(/[\\d.]+/g).slice(0,3).map(n => n/255).map(n=>n<=0.04045?n/12.92:((n+0.055)/1.055)**2.4).reduce((a,n,i)=>a+n*[.2126,.7152,.0722][i],0);
      function contrast(a,b) { const [x,y]=[lum(a),lum(b)].sort((x,y)=>y-x); return (x+.05)/(y+.05); }
      const read=document.querySelector('#note-dialog'), bar=document.querySelector('${bar}');
      const boxes=[...document.querySelectorAll('.related-dismiss, ${bar} button:not([hidden])')].map(n=> {
        const r=n.getBoundingClientRect(), st=getComputedStyle(n), bg=getComputedStyle(n.closest('${bar}') || read).backgroundColor;
        return [r.width,r.height,contrast(st.color,bg),st.opacity,r.left,r.right];
      });
      return { boxes, width: document.documentElement.scrollWidth, reader: read.scrollWidth, bar: contrast(getComputedStyle(bar).color,getComputedStyle(bar).backgroundColor) };
    })()`);
    assert.equal(visuals.width, 375);
    assert.equal(visuals.reader, 375);
    assert.ok(visuals.bar >= 7, JSON.stringify(visuals));
    assert.ok(visuals.boxes.length >= 3);
    for (const [w, h, ratio, opacity, left, right] of visuals.boxes) {
      assert.ok(w >= 48 && h >= 48 && ratio >= 7 && opacity === '1' && left >= 0 && right <= 375, JSON.stringify(visuals));
    }
    await page.xclick(`${bar} [data-action="undo-walk-feedback"]`, true);
    await page.show(dismiss(a.id));
  }
  await page.evaluate(`Object.defineProperty(navigator, 'onLine', { configurable:true, value:false }); window.dispatchEvent(new Event('offline'));`);
  assert.equal(await page.has('.related-dismiss'), false);
  await page.evaluate(`delete navigator.onLine; window.dispatchEvent(new Event('online'));`);
  await page.show(dismiss(a.id));
  await back(page);
  await settings(page);
  await page.xclick('[data-action="clear-walk-feedback"]', true);
  await until(async () => (await json(web.api(feedback))).items.length === 0, 'all cleared');
  await until(async () => !await page.has('[data-action="clear-walk-feedback"]'), 'clear button hidden');
  await closeSettings(page);
  await openNote(page, focus.id);
  await page.show(dismiss(b.id));
});
