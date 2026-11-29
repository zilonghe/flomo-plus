import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { Readable } from 'node:stream';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { createRelay } from '../relay/server.mjs';
import { applyMigrations, createAuth, digest } from '../src/auth.js';
import { packNoteContext } from '../src/retrieval.js';
import worker from '../dist/server/index.js';

const origin = 'https://weiji.test';
const date = '2026-11-25T00:00:00.000Z';
const chatPath = '/api/ai/chat';
const sessionsPath = '/api/ai/sessions';
const notesPath = '/api/notes';
const lensesPath = '/api/insights/lenses';
const reportsPath = '/api/insights/reports';
const runPath = '/api/insights/run';
const profilePath = '/api/ai/profile';
const chat = { provider: 'codex', message: 'test question', useAllNotes: false };
const scope = { range: 'all' };
const custom = { name: '验收视角', description: '合成视角', prompt: '只总结合成笔记。' };
const section = (text, tag) => text.match(new RegExp(`<${tag}>\n([\\s\\S]*?)\n</${tag}>`))?.[1];
const note = (body, extra) => ({ id: crypto.randomUUID(), body, createdAt: date, ...extra });

async function listen(t, server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections(); }));
  return `http://127.0.0.1:${server.address().port}`;
}

async function fixture(t) {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  await applyMigrations(db);
  for (const id of ['A', 'B']) {
    db.prepare("INSERT INTO auth_users (id, role, status, created_at, updated_at) VALUES (?, 'user', 'active', datetime(), datetime())").run(id);
    db.prepare(`INSERT INTO auth_sessions (id, user_id, token_hash, kind, label, created_at, last_used_at, expires_at)
      VALUES (?, ?, ?, 'web', 'synthetic', datetime(), datetime(), '2999-01-01T00:00:00.000Z')`).run(id, id, digest(`${id}-cookie`));
  }
  const DB = {
    prepare(sql) {
      const stmt = db.prepare(sql);
      return { bind: (...args) => ({
        rows: () => ({ results: stmt.all(...args) }),
        first: async () => stmt.get(...args) ?? null,
        all: async () => ({ results: stmt.all(...args) }),
      }) };
    },
    async batch(statements) {
      db.exec('BEGIN');
      try {
        const results = statements.map(statement => statement.rows());
        db.exec('COMMIT');
        return results;
      } catch (error) {
        db.exec('ROLLBACK');
        throw error;
      }
    },
  };
  const env = { DB };
  const auth = createAuth(db, { origin, providers: new Map() });
  const handle = async request => await auth.handle(request, new URL(request.url), '127.0.0.1') ?? await worker.fetch(request, env);
  const call = (path, { body, user = 'A', method = body ? 'POST' : 'GET', status = 200 } = {}) => {
    const request = new Request(origin + path, { method, headers: {
      ...(user ? { Cookie: `weiji_session=${user}-cookie` } : {}),
      ...(method !== 'GET' ? { Origin: origin } : {}),
      ...(body ? { 'Content-Type': 'application/json' } : {}),
    }, body: body && JSON.stringify(body) });
    return handle(request).then(async response => {
      if (response.status !== status) assert.fail(`${method} ${path}: expected ${status}, got ${response.status} ${await response.text()}`);
      return response;
    });
  };
  const json = (...args) => call(...args).then(response => response.json());
  const post = (path, body, opts) => json(path, { body, ...opts });
  const create = async item => (await post(notesPath, { id: item.id, note: item, expectedRevision: 0 })).note;
  const remove = (id, expectedRevision, opts) => post(notesPath, { id, expectedRevision, delete: true }, opts);
  return { call, handle, json, post, create, remove, env };
}

async function gateway(t, env) {
  const calls = [];
  const url = await listen(t, createServer(async (req, res) => {
    if (req.url === '/v1/models') {
      return res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ data: [{ id: 'gemini-3-flash' }] }));
    }
    if (req.url !== '/v1/chat/completions') return res.writeHead(404).end();
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const input = JSON.parse(Buffer.concat(chunks));
    calls.push(input);
    const content = '## 合成回复\n基于笔记 [N1]。';
    if (input.stream) {
      res.writeHead(200, { 'Content-Type': 'text/event-stream' }).end(
        `data: ${JSON.stringify({ choices: [{ delta: { content } }] })}\n\ndata: [DONE]\n\n`);
    } else {
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ choices: [{ message: { content } }] }));
    }
  }));
  Object.assign(env, { OPENAI_BASE_URL: url + '/v1', OPENAI_API_KEY: 'test-gateway-token', OPENAI_MODEL: 'gemini-3-flash' });
  return { calls, latest: () => calls.at(-1).messages.at(-1).content };
}

async function done(pending) {
  const response = await pending;
  assert.match(response.headers.get('Content-Type'), /^text\/event-stream/);
  const raw = await response.text();
  assert.ok(raw.startsWith(': connected\n\n'));
  assert.doesNotMatch(raw, /^event: error$/m);
  const frame = raw.match(/^event: done\ndata: (.+)$/m);
  assert.ok(frame, raw);
  return JSON.parse(frame[1]);
}

test('[P0-1] 笔记 CRUD、409 冲突、墓碑与读书元数据', async t => {
  const { create, post, json, remove } = await fixture(t);
  const item = note('阅读合成正文 #reading', { reading: { bookTitle: '合成书名', chapter: '第一章' } });
  assert.equal((await create(item)).revision, 1);
  const changed = { ...item, body: '更新的正文 #reading', reading: { ...item.reading, chapter: '第二章' } };
  const updated = (await post(notesPath, { id: item.id, expectedRevision: 1, note: changed })).note;
  assert.equal(updated.revision, 2);
  const conflict = await post(notesPath, { id: item.id, expectedRevision: 1, note: item }, { status: 409 });
  assert.deepEqual(conflict.current.note, updated);
  const { notes } = await json(notesPath);
  assert.deepEqual(notes, [updated]);
  assert.equal(notes[0].reading.bookTitle, '合成书名');
  assert.equal(notes[0].reading.chapter, '第二章');
  const preview = await post('/api/insights/preview', { scope: { ...scope, tags: ['reading'] } });
  assert.equal(preview.noteCount, 1);
  assert.equal(preview.tagCount, 1);
  const tombstone = { id: item.id, revision: 3 };
  assert.deepEqual((await remove(item.id, 2)).deleted, tombstone);
  assert.deepEqual(await json(notesPath), { notes: [], deleted: [tombstone] });
  assert.deepEqual((await post(notesPath, { id: item.id, expectedRevision: 0, note: item }, { status: 409 })).current.deleted, tombstone);
});

test('[P0-2] 漫步引用去聊新建与续聊严格区分当前笔记、用户引用与历史召回', async t => {
  const { create, call, post, json, env } = await fixture(t);
  const { calls, latest } = await gateway(t, env);
  const [a, b, c, d] = await Promise.all(['焦点' + '长'.repeat(2998), '关联一', '关联二', 'uniquehistory 历史召回'].map(body => create(note(body))));
  const question = { ...chat, message: 'uniquehistory', useAllNotes: true, referencedNoteIds: [a.id, b.id, c.id] };
  const refs = [a, b, c, d].map((item, i) => [`N${i + 1}`, item.id]);
  const initial = await post(chatPath, { ...question, sourceNoteId: a.id });
  const continued = await done(call(chatPath, { body: { ...question, sessionId: initial.session.id, expectedVersion: 1, stream: true } }));
  assert.deepEqual(calls.map(input => input.stream), [false, true]);
  for (const input of calls) {
    const text = input.messages.at(-1).content;
    const focus = section(text, '当前笔记');
    assert.equal(focus, `[N1] (2026-11-25 | 日志) ${a.body}`);
    assert.match(section(text, '用户引用笔记'), /^\[N2\].*关联一\n\n\[N3\].*关联二$/);
    assert.match(section(text, '相关历史笔记'), /^\[N4\].*uniquehistory 历史召回$/);
  }
  assert.equal(initial.session.sourceNoteId, a.id);
  assert.equal(continued.session.sourceNoteId, a.id);
  assert.equal(continued.session.version, 2);
  const persisted = (await json(`${sessionsPath}/${initial.session.id}`)).session;
  assert.deepEqual(persisted.turns.filter(turn => turn.role === 'assistant').map(turn => turn.citations[0].excerpt.length), [2000, 2000]);
  assert.deepEqual(continued.citations.map(citation => [citation.ref, citation.noteId]), refs.slice(0, 1));
  await post(chatPath, { ...question, sessionId: initial.session.id, expectedVersion: 2, referencedNoteIds: [b.id, c.id] });
  assert.equal(section(latest(), '当前笔记'), undefined);
  assert.match(section(latest(), '用户引用笔记'), /^\[N1\].*关联一\n\n\[N2\].*关联二$/);
  assert.match(section(latest(), '相关历史笔记'), /^\[N3\].*uniquehistory 历史召回$/);
});

test('[P0-3] 全局对话引用不误标当前笔记且会话生命周期完整', async t => {
  const { create, post, json, env } = await fixture(t);
  const { latest, calls } = await gateway(t, env);
  const a = await create(note('显式引用 A'));
  const b = await create(note('显式引用 B'));
  const first = { ...chat, referencedNoteIds: [a.id], clientRequestId: 'global-first' };
  const initial = await post(chatPath, first);
  const id = initial.session.id;
  assert.equal(initial.session.origin, 'global');
  assert.equal(initial.session.sourceNoteId, null);
  assert.equal(section(latest(), '当前笔记'), undefined);
  assert.match(section(latest(), '用户引用笔记'), /^\[N1\].*显式引用 A$/);
  const replay = await post(chatPath, first);
  assert.equal(replay.deduplicated, true);
  assert.deepEqual(replay.session, initial.session);
  assert.equal(calls.length, 1);
  const next = { ...chat, sessionId: id, expectedVersion: 1, referencedNoteIds: [a.id, b.id], clientRequestId: 'global-next' };
  const continued = await post(chatPath, next);
  assert.equal(continued.session.turns.length, 4);
  assert.equal(section(latest(), '当前笔记'), undefined);
  assert.match(section(latest(), '用户引用笔记'), /^\[N1\].*显式引用 A\n\n\[N2\].*显式引用 B$/);
  assert.equal((await post(chatPath, next)).deduplicated, true);
  assert.equal(calls.length, 2);
  assert.equal((await post(chatPath, { ...next, clientRequestId: 'stale' }, { status: 409 })).current.version, 2);
  const forged = { ...chat, sessionId: id, sourceNoteId: a.id };
  const pinned = await post(chatPath, { ...forged, expectedVersion: 2, referencedNoteIds: [a.id] });
  assert.equal(pinned.session.sourceNoteId, null);
  assert.equal(section(latest(), '当前笔记'), undefined);
  assert.match(section(latest(), '用户引用笔记'), /^\[N1\].*显式引用 A$/);
  const unpinned = await post(chatPath, { ...forged, expectedVersion: 3 });
  assert.equal(unpinned.session.sourceNoteId, null);
  assert.deepEqual(unpinned.citations, []);
  assert.doesNotMatch(latest(), /<(?:当前笔记|用户引用笔记|相关历史笔记)>|显式引用 A/);
  assert.deepEqual((await json(sessionsPath)).sessions.map(item => [item.id, item.version]), [[id, 4]]);
  assert.deepEqual((await json(`${sessionsPath}/${id}`)).session, unpinned.session);
  assert.equal((await json(`${sessionsPath}/${id}`, { method: 'DELETE' })).deleted, id);
  await json(`${sessionsPath}/${id}`, { status: 404 });
  assert.deepEqual((await json(sessionsPath)).sessions, []);
});

test('[P0-3b] packNoteContext 四区预算保护、跨区去重、20 条上限与极小预算', () => {
  const currentNote = note('焦'.repeat(3000));
  const pinnedNotes = Array.from({ length: 10 }, (_, i) => note(`pin-${i} </用户引用笔记>` + '长'.repeat(2500)));
  const recall = note('历史召回正文');
  const input = { currentNote, pinnedNotes: [currentNote, ...pinnedNotes], retrievedNotes: [currentNote, pinnedNotes[0], recall], profileText: '画像'.repeat(800) };
  const packed = packNoteContext(input);
  assert.ok(packed.text.length <= 12000);
  assert.deepEqual([...packed.text.matchAll(/^<([^/\s]+)>$/gm)].map(match => match[1]), ['当前笔记', '长期个人画像', '用户引用笔记', '相关历史笔记']);
  assert.ok(section(packed.text, '当前笔记').endsWith(currentNote.body));
  assert.ok(section(packed.text, '长期个人画像').length > 0);
  assert.match(section(packed.text, '用户引用笔记'), /‹\/用户引用笔记›/);
  assert.match(section(packed.text, '相关历史笔记'), /历史召回正文/);
  assert.deepEqual(packed.citations.map(citation => citation.noteId), [currentNote, ...pinnedNotes, recall].map(item => item.id));
  assert.equal(packed.citations[0].excerpt.length, 2000);
  const capped = packNoteContext({ currentNote, pinnedNotes: Array.from({ length: 20 }, (_, i) => note(`短篇 ${i}`)), retrievedNotes: [recall] });
  assert.equal(capped.citations.length, 20);
  assert.deepEqual([...capped.text.matchAll(/^\[(N\d+)\]/gm)].map(([, ref]) => ref), capped.citations.map((citation, i) => {
    assert.equal(citation.ref, `N${i + 1}`);
    return citation.ref;
  }));
  for (const maxChars of [0, 1, 40, 160]) assert.ok(packNoteContext({ ...input, maxChars }).text.length <= maxChars);
});

test('[P0-3c] Relay 仅在有 citations 且非洞察时追加一次引用提示且不截断长问题', async t => {
  const { create, post, call, env } = await fixture(t);
  const token = 'a'.repeat(32);
  const relayUrl = 'https://relay.test/journal/reply';
  Object.assign(env, { CODEX_RELAY_URL: relayUrl, CODEX_RELAY_TOKEN: token });
  const captured = [];
  const mock = await listen(t, createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    captured.push(JSON.parse(Buffer.concat(chunks)));
    res.writeHead(200, { 'Content-Type': 'application/json' }).end('{"reply":"合成回复 [N1]"}');
  }));
  const received = [];
  const real = await listen(t, createRelay({ token }, async input => {
    received.push(input);
    return '合成回复 [N1]';
  }));
  let destination = mock;
  const fetchOriginal = globalThis.fetch;
  t.mock.method(globalThis, 'fetch', (input, opts) => {
    assert.equal(String(input), relayUrl);
    return fetchOriginal(`${destination}/journal/reply`, opts);
  });
  const focus = await create(note('relaytopic 焦点'));
  await create(note('relaytopic 相关历史'));
  const cited = { ...chat, referencedNoteIds: [focus.id] };
  const legacy = (message, options) => post('/api/ai', {
    provider: 'codex', note: focus.body, includeRelated: true, history: [{ role: 'user', text: message }], ...options,
  });
  const hint = /\n?使用(?:历史)?笔记时，直接写资料中的 \[N1\] 等编号，不要用反引号或代码块包裹。/g;
  const assertQuestion = ({ history }, question, hints, { separate = false, earlier = 0 } = {}) => {
    assert.ok(history.length <= 12);
    assert.ok(history.every(turn => turn.text.length <= 4000));
    const latest = history.slice(earlier).map(turn => {
      assert.equal(turn.role, 'user');
      return turn.text;
    });
    if (separate) assert.match(latest.at(-1), /^使用(?:历史)?笔记时/);
    const text = latest.join('');
    assert.equal([...text.matchAll(hint)].length, hints);
    assert.equal(text.replace(hint, ''), question);
  };
  const first = await post(chatPath, cited);
  assertQuestion(captured.at(-1), cited.message, 1);
  const long = 'HEAD' + 'q'.repeat(3993) + 'TAIL';
  assert.equal(long.length, 4001);
  await post(chatPath, { ...cited, message: long });
  assertQuestion(captured.at(-1), long, 1);
  await legacy(long, { noteId: focus.id });
  assert.match(captured.at(-1).note, /<相关历史笔记>/);
  assertQuestion(captured.at(-1), long, 1);
  await legacy('没有召回');
  assertQuestion(captured.at(-1), '没有召回', 0);
  assert.doesNotMatch(captured.at(-1).history.map(turn => turn.text).join(''), /\[N1\]/);

  const { lens } = await post(lensesPath, custom);
  await post(runPath, { lensId: lens.id, provider: 'codex', scope });
  const insight = captured.at(-1);
  assert.doesNotMatch(insight.history.map(turn => turn.text).join(''), hint);
  assert.match(insight.history.map(turn => turn.text).join(''), /\[N1\]/);

  const full = 'a'.repeat(4000) + 'b'.repeat(4000);
  const continuation = { ...cited, message: full, sessionId: first.session.id, expectedVersion: 1 };
  await post(chatPath, continuation);
  assert.deepEqual(captured.at(-1).history.slice(0, 2).map(turn => turn.role), ['user', 'assistant']);
  assertQuestion(captured.at(-1), full, 1, { earlier: 2, separate: true });

  const atLimit = 'q'.repeat(48000);
  const twelve = [{ role: 'user', text: atLimit }];
  await legacy(atLimit, { history: [{ role: 'user', text: 'old question' }, { role: 'assistant', text: 'old answer' }, ...twelve] });
  assert.equal(captured.at(-1).history.length, 12);
  assertQuestion(captured.at(-1), atLimit, 0);
  const count = captured.length;
  for (const input of [
    { history: [{ role: 'user', text: atLimit + 'x' }] },
    { history: twelve, noteId: focus.id },
    { history: [{ role: 'user', text: '\u0000'.repeat(48000) }] }, // JSON escaping exceeds Relay's wire byte limit.
  ]) {
    const error = await post('/api/ai', { provider: 'codex', note: focus.body, includeRelated: true, ...input }, { status: 400 });
    assert.match(error.error, /问题过长/);
    assert.equal(captured.length, count);
  }
  const impossible = 'X' + ' '.repeat(4000) + 'Y';
  await call(chatPath, { body: { ...cited, message: impossible, stream: true }, status: 400 });
  assert.equal(captured.length, count);

  destination = real;
  for (const question of ['a'.repeat(3999) + ' ' + 'b'.repeat(4000), 'a'.repeat(3999) + '😀b', full]) {
    await post(chatPath, { ...cited, message: question });
    const input = received.at(-1);
    assertQuestion(input, question, 1, { separate: question === full });
    assert.ok(input.history.every(turn => !/[\uD800-\uDBFF]$|^[\uDC00-\uDFFF]/.test(turn.text)));
  }
  await legacy(atLimit);
  assertQuestion(received.at(-1), atLimit, 0);
  assert.equal(received.length, 4);
});

test('[P0-4] 洞察预览、自定义视角、报告生成续聊与个人画像开关', async t => {
  const { create, call, json, post, env } = await fixture(t);
  const { latest } = await gateway(t, env);
  await create(note('第一条 #daily #reading'));
  await create(note('第二条 #reading', { createdAt: '2026-11-24T00:00:00Z' }));
  const stats = await post('/api/insights/preview', { scope });
  assert.deepEqual([stats.noteCount, stats.tagCount, stats.dayCount], [2, 2, 2]);
  const builtin = (await json(lensesPath)).lenses.find(item => item.builtin);
  await post(lensesPath, { ...custom, id: builtin.id }, { status: 403 });
  await json(`${lensesPath}/${builtin.id}`, { method: 'DELETE', status: 403 });
  const { lens } = await post(lensesPath, custom);
  assert.equal(lens.name, custom.name);
  const changed = (await post(lensesPath, { ...custom, id: lens.id, name: '改名视角' })).lens;
  assert.equal(changed.name, '改名视角');
  assert.deepEqual((await json(lensesPath)).lenses.find(item => item.id === lens.id), changed);
  const profile = '合成用户画像：偏好短句。';
  await post(profilePath, { content: profile, enabled: true });
  const { report } = await done(call(runPath, { body: { lensId: lens.id, provider: 'codex', scope, stream: true, useProfile: true } }));
  assert.equal(report.lensId, lens.id);
  assert.equal(report.analyzedCount, 2);
  assert.equal(report.citations[0].ref, 'N1');
  assert.equal(section(latest(), '长期个人画像'), profile);
  const reportRoute = `${reportsPath}/${report.id}`;
  assert.deepEqual((await json(reportRoute)).report, report);
  assert.deepEqual((await json(reportsPath)).reports.map(item => item.id), [report.id]);

  const follow = await post(chatPath, { ...chat, message: `[洞察上下文：${report.title}]\n${report.content}\n\n[追问]\n请展开` });
  assert.equal(follow.session.origin, 'insight');
  assert.equal(section(latest(), '长期个人画像'), profile);
  const continued = await post(chatPath, { ...chat, sessionId: follow.session.id, expectedVersion: 1 });
  assert.equal(continued.session.origin, 'insight');
  await post(profilePath, { content: profile, enabled: false });
  for (const [path, body] of [[chatPath, chat], [runPath, { lensId: lens.id, provider: 'codex', scope, useProfile: true }]]) {
    await post(path, body);
    assert.equal(section(latest(), '长期个人画像'), undefined);
    assert.ok(!latest().includes(profile));
  }
  assert.equal((await json(reportRoute, { method: 'DELETE' })).deleted, report.id);
  await json(reportRoute, { status: 404 });
  assert.equal((await json(`${lensesPath}/${lens.id}`, { method: 'DELETE' })).deleted, lens.id);
  assert.ok(!(await json(lensesPath)).lenses.some(item => item.id === lens.id));
});

test('[P0-5] 认证拦截、多账号强隔离与管理员权限', async t => {
  const { create, post, json, remove, env } = await fixture(t);
  await gateway(t, env);
  for (const [path, body] of [[notesPath], [chatPath, chat], [reportsPath]]) await json(path, { user: null, body, status: 401 });
  const privateNote = await create(note('账号 A 私有正文'));
  const { session } = await post(chatPath, { ...chat, referencedNoteIds: [privateNote.id] });
  const { lens } = await post(lensesPath, custom);
  const { report } = await post(runPath, { lensId: lens.id, provider: 'codex', scope });
  const other = { user: 'B' };
  assert.deepEqual((await json(notesPath, other)).notes, []);
  const attempted = await remove(privateNote.id, privateNote.revision, { ...other, status: 409 });
  assert.equal(attempted.current, null);
  const storedNote = (await json(notesPath)).notes.find(item => item.id === privateNote.id);
  assert.equal(storedNote.body, privateNote.body);
  assert.equal(storedNote.revision, privateNote.revision);
  for (const [path, key, item] of [[sessionsPath, 'sessions', session], [lensesPath, 'lenses', lens], [reportsPath, 'reports', report]]) {
    assert.ok(!(await json(path, other))[key].some(x => x.id === item.id));
    await json(`${path}/${item.id}`, { ...other, method: 'DELETE', status: 404 });
    if (key !== 'lenses') await json(`${path}/${item.id}`, { ...other, status: 404 });
    assert.ok((await json(path))[key].some(x => x.id === item.id));
  }
  assert.deepEqual((await json(`${sessionsPath}/${session.id}`)).session, session);
  assert.deepEqual((await json(`${reportsPath}/${report.id}`)).report, report);
  for (const route of ['/api/admin/invites', '/api/admin/obsidian/status']) await json(route, { ...other, status: 403 });
});
async function serve(t, handle) {
  return listen(t, createServer(async (req, res) => {
    try {
      const headers = new Headers(req.headers);
      headers.set('Cookie', 'weiji_session=A-cookie');
      if (headers.get('origin') === `http://${req.headers.host}`) headers.set('Origin', origin);
      const hasBody = req.method !== 'GET' && req.method !== 'HEAD';
      const response = await handle(new Request(origin + req.url, { method: req.method, headers,
        ...(hasBody ? { body: Readable.toWeb(req), duplex: 'half' } : {}),
      }));
      res.writeHead(response.status, Object.fromEntries(response.headers));
      if (response.body) Readable.fromWeb(response.body).on('error', error => res.destroy(error)).pipe(res);
      else res.end();
    } catch (error) {
      res.writeHead(500).end(error.message);
    }
  }));
}

async function until(fn, description) {
  for (let i = 0; i < 400; i++) {
    const result = await fn();
    if (result) return result;
    await delay(25);
  }
  assert.fail(`Timed out: ${description}`);
}

async function browser(t) {
  const chrome = process.env.WEIJI_TEST_CHROME;
  assert.ok(chrome, 'Set WEIJI_TEST_CHROME to a real Chromium executable');
  const dir = await mkdtemp(join(tmpdir(), 'weiji-p0-chrome-'));
  const child = spawn(chrome, ['--headless', '--disable-gpu', '--disable-dev-shm-usage', '--disable-background-networking',
    '--no-first-run', ...(process.getuid?.() === 0 ? ['--no-sandbox'] : []), '--remote-debugging-port=0',
    `--user-data-dir=${dir}`, 'about:blank'], { stdio: 'ignore' });
  let socket, spawnError;
  child.on('error', error => { spawnError = error; });
  t.after(async () => {
    socket?.close();
    if (child.pid && child.exitCode === null && child.signalCode === null) {
      const exit = once(child, 'exit');
      child.kill();
      await exit;
    }
    await rm(dir, { recursive: true, force: true, maxRetries: 3 });
  });
  const port = await until(async () => {
    if (spawnError) throw spawnError;
    assert.equal(child.exitCode, null, 'Chromium exited before exposing CDP');
    return (await readFile(join(dir, 'DevToolsActivePort'), 'utf8').catch(() => '')).split('\n')[0];
  }, 'Chromium CDP port');
  const page = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
  socket = new WebSocket(page.webSocketDebuggerUrl);
  await once(socket, 'open');
  const commands = new Map();
  const errors = [];
  let sequence = 0;
  socket.addEventListener('message', ({ data }) => {
    const message = JSON.parse(data);
    if (message.method === 'Runtime.exceptionThrown') errors.push(message.params.exceptionDetails);
    if (message.method === 'Runtime.consoleAPICalled' && message.params.type === 'error') errors.push(message.params.args);
    const pending = commands.get(message.id);
    if (!pending) return;
    commands.delete(message.id);
    if (message.error) pending.reject(new Error(message.error.message));
    else pending.resolve(message.result);
  });
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const id = ++sequence;
    commands.set(id, { resolve, reject });
    socket.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async expression => {
    const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (exceptionDetails) throw new Error(result.description ?? exceptionDetails.text);
    return result.value;
  };
  const wait = (expression, label) => until(() => evaluate(expression), label);
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
  return { evaluate, wait, errors, navigate: url => send('Page.navigate', { url }) };
}

test('[P0-6] Chromium 端到端主链路：新建、漫步引用去聊、引用回跳与零报错', { timeout: 30_000 }, async t => {
  const { create, handle, json, env } = await fixture(t);
  const { latest } = await gateway(t, env);
  const peer = await create(note('walkfixture 预置关联笔记 #walk'));
  const written = 'walkfixture 浏览器新建正文 #walk';
  const web = await serve(t, handle);
  const { evaluate, wait, errors, navigate } = await browser(t);
  const click = selector => evaluate(`(() => { const node = document.querySelector(${JSON.stringify(selector)});
    if (!node?.getClientRects().length || node.disabled) throw Error('Button not visible/enabled: ' + ${JSON.stringify(selector)});
    node.click(); })()`);
  const fill = (selector, text) => evaluate(`(() => { const input = document.querySelector(${JSON.stringify(selector)});
    input.focus(); input.value = ${JSON.stringify(text)}; input.dispatchEvent(new Event('input', { bubbles: true })); })()`);
  await navigate(web);
  await wait(`document.querySelector('#note-body')?.disabled === false`, 'composer ready');
  await fill('#note-body', written);
  await click('#save-note');
  await wait(`document.querySelector('#note-list')?.textContent.includes(${JSON.stringify(written)})`, 'new note in timeline');
  const created = (await json(notesPath)).notes.find(item => item.body === written);
  assert.ok(created, 'new note was persisted');
  await click('[data-action="open-random-walk"]');
  await wait(`document.querySelector('#note-dialog')?.open && !document.querySelector('#reader-related').hidden &&
    !!document.querySelector('#reader-related-list .related-note')?.getClientRects().length`, 'random focus and related note visible');
  const focusBody = await evaluate(`document.querySelector('#detail-body').textContent`);
  const relatedId = await evaluate(`document.querySelector('#reader-related-list .related-note').dataset.openNote`);
  const focus = [peer, created].find(item => item.body === focusBody);
  assert.ok(focus, focusBody);
  const related = [peer, created].find(item => item.id === relatedId);
  assert.ok(related && related.id !== focus.id);
  await click('button[data-action="reader-options"]');
  await click('[data-action="open-note-ai-chat"]');
  await wait(`!document.querySelector('#ai-chat-view').hidden && !document.querySelector('#note-dialog').open &&
    !document.querySelector('#ai-chat-input').disabled`, 'walk opens the chat composer');
  await fill('#ai-chat-input', '请总结漫步笔记。');
  await wait(`!document.querySelector('#ai-chat-send').disabled`, 'walk chat ready to send');
  await click('#ai-chat-send');
  const citation = `#ai-turns button.citation-chip[data-cite-note-id="${focus.id}"]`;
  await wait(`document.querySelector(${JSON.stringify(citation)})?.textContent.includes('[N1]')`, 'model reply contains focus citation');
  assert.ok(section(latest(), '当前笔记').endsWith(focus.body));
  assert.ok(section(latest(), '用户引用笔记').endsWith(related.body));
  await click(citation);
  await wait(`document.querySelector('#note-dialog').open && document.querySelector('#detail-body').textContent === ${JSON.stringify(focusBody)}`, 'citation reopens focus');
  await click('[data-action="reader-back"]');
  await click('[data-action="ai-new-session"]');
  await wait(`!document.querySelector('#ai-empty').hidden && !!document.querySelector('#ins-lens-grid button')?.getClientRects().length`, 'insight views visible');
  await click('#notes-topbar [data-ai-nav]:not([hidden]) .desktop-only[data-action="open-settings"]');
  await click('[data-action="settings-pane"][data-pane="ai"]');
  await click('[data-action="profile-pane"][data-pane="style"]');
  await wait(`document.querySelector('#settings-dialog').open && !!document.querySelector('#profile-pane-style').getClientRects().length &&
    !document.querySelector('#style-status').textContent && document.querySelector('[data-action="style-reload"]').hidden`, 'writing style panel loaded');
  assert.deepEqual(errors, []);
});

test('[P1-1] Flomo 与微信读书官方批量导入幂等且不复活删除墓碑', { timeout: 30_000 }, async t => {
  const { post, json, remove, handle } = await fixture(t);
  const web = await serve(t, handle);
  const { evaluate, wait, navigate } = await browser(t);
  await navigate(web);
  await wait(`document.readyState === 'complete' && !!document.querySelector('#note-body')`, 'Flomo parser host loaded');
  const html = [1, 2].map(id => `<div class="memo" data-memo-id="fixture-${id}"><div class="time">2026-11-25 09:00:00</div><div class="content"><p>Flomo 合成正文 ${id}</p></div></div>`).join('');
  const sourceFlomo = () => evaluate(`import('/flomo.js').then(async m => (await m.parseFlomoHTML(${JSON.stringify(html)})).notes)`);
  const fetchOriginal = globalThis.fetch;
  t.mock.method(globalThis, 'fetch', (input, opts) => {
    if (String(input).startsWith('http://127.0.0.1:')) return fetchOriginal(input, opts);
    assert.equal(String(input), 'https://i.weread.qq.com/api/agent/gateway');
    const { api_name: route } = JSON.parse(opts.body);
    if (route === '/review/list/mine') return Promise.resolve(Response.json({ reviews: [], totalCount: 0 }));
    assert.equal(route, '/book/bookmarklist');
    return Promise.resolve(Response.json({
      book: { title: '合成读书书名' }, chapters: [{ chapterUid: 1, title: '合成章节' }],
      updated: [1, 2].map(id => ({ type: 1, bookmarkId: `mark-${id}`, chapterUid: 1, createTime: 1795545600, markText: `微信读书合成正文 ${id}` })),
    }));
  });
  const sourceWeread = async () => (await post('/api/weread/notes', { apiKey: 'wrk-synthetic', bookId: 'fixture-book' })).notes;
  for (const [path, source] of [['/api/import/flomo', sourceFlomo], ['/api/import/weread', sourceWeread]]) {
    const notes = await source();
    assert.equal(notes.length, 2, path);
    const initial = await post(path, { notes });
    assert.equal(initial.skipped, 0);
    assert.deepEqual(initial.notes.map(x => x.id), notes.map(x => x.id));
    assert.ok(initial.notes.every(x => x.revision === 1));
    const regenerated = await source();
    assert.deepEqual(regenerated.map(x => x.id), notes.map(x => x.id));
    const before = await json(notesPath);
    assert.deepEqual(await post(path, { notes: regenerated }), { notes: [], skipped: notes.length });
    assert.deepEqual(await json(notesPath), before);
    const id = initial.notes[0].id;
    const { deleted } = await remove(id, 1);
    const reimported = (await source()).find(item => item.id === id);
    assert.deepEqual(await post(path, { notes: [reimported] }), { notes: [], skipped: 1 });
    const after = await json(notesPath);
    assert.ok(!after.notes.some(item => item.id === id));
    assert.deepEqual(after.deleted.find(item => item.id === id), deleted);
  }
});