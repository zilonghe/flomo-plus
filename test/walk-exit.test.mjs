import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import worker from '../dist/server/index.js';

const date = '2026-11-29T12:00:00Z';
const notes = Array.from({ length: 18 }, (_, i) => ({
  id: `00000000-0000-4000-8000-${String(i).padStart(12, '0')}`,
  body: `关联笔记 ${i} · ` + 'harbor, lantern and ocean. '.repeat(16),
  createdAt: date, revision: 1, turns: [],
}));
const session = {
  id: 'walk-exit-session', title: '漫步引文', version: 1, origin: 'global', createdAt: date,
  turns: [
    { role: 'user', text: '查看旧笔记' },
    { role: 'assistant', text: '相关笔记的背景。\n\n'.repeat(36) + '原笔记 `[N1]`',
      citations: [{ ref: 'N1', noteId: notes[0].id, excerpt: notes[0].body, createdAt: date }] },
  ],
};

async function until(read, message) {
  const deadline = Date.now() + 6000;
  do {
    const value = await read();
    if (value) return value;
    await delay(40);
  } while (Date.now() < deadline);
  assert.fail('Timed out: ' + message);
}

async function fixture(t, width = 1280, height = 800) {
  let snapshot = { notes, deleted: [] }, etag = '"notes-1"';
  const write = Promise.withResolvers(), release = Promise.withResolvers();
  const { turns, ...summary } = session;
  const responses = {
    '/api/session': { user: { id: 'walk-exit', name: 'Walk Exit' }, authMode: 'oauth', codexAvailable: true, walkFeedback: [] },
    '/api/ai/models': { models: [] },
    '/api/ai/sessions': { sessions: [summary] },
    ['/api/ai/sessions/' + session.id]: { session },
    '/api/insights/lenses': { lenses: [] },
    '/api/insights/reports': { reports: [] },
    '/api/ai/profile': { profile: null },
  };
  const server = createServer(async (req, res) => {
    try {
      const url = new URL(req.url, 'http://127.0.0.1');
      const path = url.pathname;
      const related = path.match(/^\/api\/notes\/([^/]+)\/related$/);
      let response;
      if (path === '/api/notes' && req.method === 'GET') {
        response = req.headers['if-none-match'] === etag
          ? new Response(null, { status: 304 }) : Response.json(snapshot, { headers: { ETag: etag } });
      } else if (path === '/api/notes' && req.method === 'POST') {
        write.resolve(JSON.parse(Buffer.concat(await Array.fromAsync(req))));
        await release.promise;
        response = Response.json({ error: '测试：删除未完成' }, { status: 500 });
      } else if (related) {
        response = Response.json({ related: snapshot.notes.filter(note => note.id !== related[1]).slice(0, 3) });
      } else if (Object.hasOwn(responses, path)) {
        response = Response.json(responses[path]);
      } else {
        response = await worker.fetch(new Request(url, { headers: { 'oai-authenticated-user-id': 'walk-exit' } }), {});
      }
      res.writeHead(response.status, Object.fromEntries(response.headers));
      res.end(Buffer.from(await response.arrayBuffer()));
    } catch (error) {
      res.writeHead(500).end(error.message);
    }
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => { release.resolve(); server.closeAllConnections(); server.close(resolve); }));

  const chrome = process.env.WEIJI_TEST_CHROME;
  assert.ok(chrome, 'WEIJI_TEST_CHROME is required');
  const dir = await mkdtemp(join(tmpdir(), 'walk-exit-cdp-'));
  const child = spawn(chrome, ['--headless', '--disable-gpu', '--disable-dev-shm-usage', '--no-first-run',
    ...(process.getuid?.() === 0 ? ['--no-sandbox'] : []), '--remote-debugging-port=0', '--user-data-dir=' + dir, 'about:blank'], { stdio: 'ignore' });
  let ws;
  const exited = once(child, 'close');
  t.after(async () => {
    ws?.close();
    try {
      if (child.exitCode === null && child.signalCode === null) { child.kill(); await exited; }
    } finally {
      await rm(dir, { recursive: true, force: true, maxRetries: 3 });
    }
  });
  const port = await until(async () => (await readFile(join(dir, 'DevToolsActivePort'), 'utf8').catch(() => '')).split('\n')[0], 'CDP port');
  const [page] = await fetch(`http://127.0.0.1:${port}/json/list`).then(r => r.json());
  ws = new WebSocket(page.webSocketDebuggerUrl);
  await once(ws, 'open');
  let id = 0;
  const pending = new Map();
  let dialogOpened;
  ws.addEventListener('message', ({ data }) => {
    const packet = JSON.parse(data), call = pending.get(packet.id);
    if (packet.method === 'Page.javascriptDialogOpening') dialogOpened?.resolve(packet.params);
    if (!call) return;
    pending.delete(packet.id);
    if (packet.error) call.reject(new Error(packet.error.message));
    else call.resolve(packet.result);
  });
  const send = (method, params = {}) => {
    const call = Promise.withResolvers(), seq = ++id;
    pending.set(seq, call);
    ws.send(JSON.stringify({ id: seq, method, params }));
    return call.promise;
  };
  const js = async expression => {
    const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (exceptionDetails) throw new Error(result.description ?? exceptionDetails.text);
    return result.value;
  };
  const theme = scheme => send('Emulation.setEmulatedMedia', { features: [
    { name: 'prefers-color-scheme', value: scheme }, { name: 'prefers-reduced-motion', value: 'reduce' },
  ] });
  await send('Page.enable');
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: width === 375 });
  if (width === 375) await send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 1 });
  await theme('light');
  await send('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/` });
  await until(() => js(`document.querySelector('#sync-state')?.dataset.status === 'ok'`), 'initial notes');
  await js('document.fonts.ready.then(() => true)');
  const click = async (selector, { preserveScroll = false } = {}) => {
    const query = JSON.stringify(selector);
    if (preserveScroll) {
      await until(() => js(`(() => { const n = document.querySelector(${query}); if (!n?.getClientRects().length) return false; n.focus({ preventScroll: true }); return document.activeElement === n; })()`), 'focus ' + selector);
      await js('document.activeElement.click()');
      return;
    }
    const { x, y } = await until(() => js(`(() => {
      const n = document.querySelector(${query});
      if (!n?.getClientRects().length) return null;
      n.scrollIntoView({ block: 'nearest' });
      const r = n.getBoundingClientRect(), x = r.x + r.width / 2, y = r.y + r.height / 2;
      return n.contains(document.elementFromPoint(x, y)) ? { x, y } : null;
    })()`), 'hit target ' + selector);
    if (width === 375) {
      await send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [{ x, y }] });
      await send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    } else {
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', clickCount: 1 });
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', clickCount: 1 });
    }
  };
  async function escape() {
    for (const type of ['rawKeyDown', 'keyUp']) {
      await send('Input.dispatchKeyEvent', { type, key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27 });
    }
  }
  async function discard(accept) {
    dialogOpened = Promise.withResolvers();
    const press = escape();
    assert.equal((await dialogOpened.promise).type, 'confirm');
    await send('Page.handleJavaScriptDialog', { accept });
    await press;
    dialogOpened = null;
  }
  await js('Math.random = () => .4');
  const action = (name, opts) => click(sel(name), opts);
  const current = () => js(`document.querySelector('#detail-body').dataset.noteId`);
  async function shuffle(fraction) {
    // Make the random choices repeatable while exercising the real buttons and navigation.
    await js(`Math.random = () => ${fraction}`);
    await action('reader-shuffle');
    return current();
  }
  async function related(exclude) {
    const id = await until(() => js(`[...document.querySelectorAll('#reader-related-list [data-open-note]')]
      .find(n => !${JSON.stringify(exclude)}.includes(n.dataset.openNote))?.dataset.openNote`), 'related note not yet visited');
    await click(`#reader-related-list [data-open-note="${id}"]`);
    assert.equal(await current(), id);
    return id;
  }
  return {
    js, send, click, action, current, shuffle, related, theme, escape, discard,
    write: write.promise, release: release.resolve,
    prune(ids) {
      snapshot = { notes: notes.filter(note => !ids.includes(note.id)), deleted: ids.map(id => ({ id, revision: 2 })) };
      etag = '"notes-2"';
      return js(`window.dispatchEvent(new Event('focus'))`);
    },
  };
}

const sel = action => `#note-dialog [data-action="${action}"]`;
const close = sel('reader-close'), random = '[data-action="open-random-walk"]';
const open = p => p.js(`document.querySelector('#note-dialog').open`);
const hidden = (p, selector) => p.js(`document.querySelector(${JSON.stringify(selector)}).hidden`);
const focused = (p, selector) => p.js(`document.activeElement.matches(${JSON.stringify(selector)})`);
const scrollY = p => p.js('window.scrollY');
const aiScroll = p => p.js(`document.querySelector('#ai-chat-thread').scrollTop`);
const visibleFocus = p => p.js(`document.querySelector('#note-dialog').contains(document.activeElement) && !!document.activeElement.getClientRects().length`);
const timeout = { timeout: 35_000 };

test('walk_exit_web_zero_hop_hidden_and_multi_hop_direct_close', timeout, async t => {
  const p = await fixture(t);
  const initialScroll = await p.js('window.scrollTo(0, 520); window.scrollY');
  assert.ok(initialScroll > 0);
  for (const opener of ['.card-open', random]) {
    await p.click(opener, { preserveScroll: true });
    assert.equal(await open(p), true);
    assert.equal(await hidden(p, close), true);
    await p.action('reader-back');
    assert.equal(await open(p), false);
    assert.equal(await scrollY(p), initialScroll);
    assert.equal(await focused(p, opener), true);
  }

  await p.click(random, { preserveScroll: true });
  const hops = [await p.current()];
  for (const next of [() => p.shuffle(.95), () => p.shuffle(.9), () => p.related(hops), () => p.related(hops)]) {
    hops.push(await next());
    assert.equal(await hidden(p, close), false);
  }
  assert.equal(new Set(hops).size, 5);
  for (let i = 3; i >= 0; i--) {
    await p.action('reader-back');
    assert.equal(await open(p), true);
    assert.equal(await p.current(), hops[i]);
    assert.equal(await hidden(p, close), i === 0);
  }
  const first = await p.current();
  const second = await p.shuffle(.95), third = await p.shuffle(.9);
  await p.related([first, second, third]);
  await p.action('reader-close');
  assert.equal(await open(p), false);
  assert.equal(await scrollY(p), initialScroll);
  assert.equal(await focused(p, random), true);
  await p.click('.card-open', { preserveScroll: true });
  assert.equal(await hidden(p, close), true);
  await p.action('reader-back');

  await p.click('[data-action=open-ai-chat]:not([hidden])');
  await p.click('[data-action=ai-toggle-sessions]');
  await p.click('[data-action=ai-select-session]');
  const citation = '#ai-turns [data-cite-note-id]';
  await until(() => p.js(`!!document.querySelector('${citation}')`), 'AI citation');
  const ai = await p.js(`(() => { const n = document.querySelector('#ai-chat-thread'); n.scrollTop = n.scrollHeight; return n.scrollTop; })()`);
  assert.ok(ai > 0);
  await p.click(citation, { preserveScroll: true });
  const aiHops = [await p.current()];
  for (let i = 0; i < 3; i++) aiHops.push(await p.related(aiHops));
  assert.equal(await hidden(p, close), false);
  await p.action('reader-close');
  assert.equal(await open(p), false);
  assert.equal(await hidden(p, '#ai-chat-view'), false);
  assert.equal(await aiScroll(p), ai);
  assert.equal(await focused(p, citation), true);
});

test('walk_exit_web_escape_and_editing_guards', timeout, async t => {
  const p = await fixture(t);
  const initialScroll = await p.js('window.scrollTo(0, 440); window.scrollY');
  assert.ok(initialScroll > 0);
  await p.click(random, { preserveScroll: true });
  const first = await p.current();
  const second = await p.shuffle(.95), third = await p.shuffle(.9);
  const last = await p.related([first, second, third]);
  await p.action('reader-options');
  assert.equal(await hidden(p, '#reader-options'), false);
  await p.escape();
  assert.equal(await hidden(p, '#reader-options'), true);
  assert.equal(await open(p), true);
  assert.equal(await p.current(), last);
  assert.equal(await focused(p, sel('reader-options')), true);

  await p.action('reader-options');
  await p.action('delete-note');
  assert.equal(await hidden(p, '#delete-confirm'), false);
  await p.escape();
  assert.equal(await hidden(p, '#delete-confirm'), true);
  assert.equal(await open(p), true);
  assert.equal(await visibleFocus(p), true);

  await p.action('edit-note');
  assert.equal(await hidden(p, close), true);
  await p.send('Input.insertText', { text: 'unsaved draft' });
  const draft = await p.js(`document.querySelector('#edit-body').value`);
  assert.match(draft, /unsaved draft/);
  for (const accept of [false, true]) {
    await p.discard(accept);
    assert.equal(await open(p), true);
    assert.equal(await p.current(), last);
    assert.equal(await hidden(p, '#edit-form'), accept);
    assert.equal(await hidden(p, close), !accept);
    assert.equal(await visibleFocus(p), true);
    if (!accept) assert.equal(await p.js(`document.querySelector('#edit-body').value`), draft);
  }

  await p.escape();
  assert.equal(await open(p), false);
  assert.equal(await scrollY(p), initialScroll);
  assert.equal(await focused(p, random), true);
  await p.click(random, { preserveScroll: true });
  assert.equal(await hidden(p, close), true);
  const deleting = await p.shuffle(.95);
  await p.action('reader-options');
  await p.action('delete-note');
  await p.action('confirm-delete');
  assert.equal((await p.write).id, deleting);
  await p.action('reader-close');
  assert.equal(await open(p), true);
  await p.escape();
  assert.equal(await open(p), true);
  assert.equal(await hidden(p, '#delete-confirm'), false);
  p.release();
  await until(async () => await hidden(p, '#delete-confirm'), 'held delete settled');
  await p.action('reader-close');
  assert.equal(await open(p), false);

  await p.click('[data-action=open-ai-chat]:not([hidden])');
  await p.click('[data-action=ai-toggle-sessions]');
  await p.click('[data-action=ai-select-session]');
  const citation = `#ai-turns [data-cite-note-id="${notes[0].id}"]`;
  await until(() => p.js(`!!document.querySelector(${JSON.stringify(citation)})`), 'AI citation');
  const ai = await p.js(`(() => { const n = document.querySelector('#ai-chat-thread'); n.scrollTop = n.scrollHeight; return n.scrollTop; })()`);
  assert.ok(ai > 0);
  await p.click(citation);
  assert.equal(await open(p), true);
  assert.equal(await p.current(), notes[0].id);
  const hops = [await p.current()];
  for (let i = 0; i < 3; i++) hops.push(await p.related(hops));
  assert.equal(await hidden(p, close), false);
  assert.equal(await focused(p, sel('reader-back')), true);

  await p.escape();
  assert.equal(await open(p), false);
  assert.equal(await hidden(p, '#ai-chat-view'), false);
  assert.equal(await aiScroll(p), ai);
  assert.equal(await focused(p, citation), true);
});

test('walk_exit_web_remote_prune_and_mobile_a11y', timeout, async t => {
  const p = await fixture(t, 375, 812);
  await p.click(random);
  const first = await p.current(), second = await p.shuffle(.95), current = await p.shuffle(.9);
  const expected = ['reader-back', 'reader-close', 'reader-shuffle', 'edit-note', 'reader-options'];
  for (const scheme of ['light', 'dark']) {
    await p.theme(scheme);
    const layout = await p.js(`(() => {
      const dialog = document.querySelector('#note-dialog');
      const lum = color => {
        const channel = color.match(/[\\d.]+/g).slice(0, 3).map(x => {
          const n = Number(x) / 255;
          return n <= .04045 ? n / 12.92 : ((n + .055) / 1.055) ** 2.4;
        });
        return channel[0] * .2126 + channel[1] * .7152 + channel[2] * .0722;
      };
      const bg = getComputedStyle(dialog.querySelector('.reader-nav')).backgroundColor;
      const boxes = [...dialog.querySelectorAll('.reader-nav button')].filter(n => n.getClientRects().length).map(n => {
        const r = n.getBoundingClientRect();
        const svg = n.querySelector('svg');
        const color = svg ? getComputedStyle(svg).stroke : getComputedStyle(n).color;
        const pair = [lum(color), lum(bg)].sort((a, b) => b - a);
        return { action: n.dataset.action, left: r.left, right: r.right, top: r.top, bottom: r.bottom,
          contrast: (pair[0] + .05) / (pair[1] + .05), hit: n.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)) };
      });
      return { width: document.documentElement.scrollWidth, dialog: dialog.scrollWidth, bg, boxes };
    })()`);
    assert.equal(layout.width, 375);
    assert.equal(layout.dialog, 375);
    assert.equal(layout.bg, scheme === 'light' ? 'rgb(250, 248, 244)' : 'rgb(21, 21, 20)');
    assert.deepEqual(layout.boxes.map(box => box.action), expected);
    for (const [i, box] of layout.boxes.entries()) {
      const label = `${scheme} ${box.action}: ${JSON.stringify(box)}`;
      assert.ok(box.left >= 0 && box.right <= 375 && box.top >= 0 && box.bottom <= 812, label);
      assert.ok(box.right - box.left >= 48 && box.bottom - box.top >= 48, label);
      assert.ok(box.hit && box.contrast >= 7, label);
      for (const other of layout.boxes.slice(i + 1)) {
        assert.ok(box.right <= other.left || other.right <= box.left || box.bottom <= other.top || other.bottom <= box.top, label);
      }
    }
  }
  await p.js(`document.querySelector(${JSON.stringify(close)}).focus()`);
  assert.equal(await focused(p, close), true);
  await p.prune([first, second]);
  await until(() => hidden(p, close), 'close hidden after remote prune');
  assert.equal(await open(p), true);
  assert.equal(await p.current(), current);
  assert.equal(await focused(p, sel('reader-back')), true);
});
