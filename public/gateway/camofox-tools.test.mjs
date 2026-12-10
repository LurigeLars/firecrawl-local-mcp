import test from 'node:test';
import assert from 'node:assert/strict';
import { CAMOFOX_TOOL_DEFINITION, appendCamofoxTool, callCamofoxTool, callCamofoxToolViaService } from './camofox-tools.mjs';

function stub(t, directStatus, directText, proxyText = null) {
  const old = globalThis.fetch, requests = [];
  t.after(() => { globalThis.fetch = old; });
  globalThis.fetch = async (url, opts) => {
    const u = new URL(url);
    const isProxy = u.hostname === 'camofox-research-proxy';
    requests.push({ url: String(url), method: opts.method, auth: opts.headers?.authorization, redirect: opts.redirect, body: opts.body });
    if (opts.method === 'POST') return new Response(JSON.stringify({ tabId: 'tab_abc', httpStatus: isProxy ? 200 : directStatus }), { status: 200 });
    if (opts.method === 'DELETE') return new Response('{}', { status: 200 });
    return new Response(JSON.stringify({ snapshot: isProxy ? proxyText : directText }), { status: 200 });
  };
  return requests;
}
const setup = { accessKey: 'a'.repeat(64), directUrl: 'http://camofox-research:9377',
  proxyUrl: 'http://camofox-research-proxy:9377', wait: async () => {} };

test('tool exposed exactly once only for allowlisted callers', () => {
  const m = { result: { tools: [] } };
  appendCamofoxTool(m, new Set());
  assert.equal(m.result.tools.length, 0);
  appendCamofoxTool(m, new Set([CAMOFOX_TOOL_DEFINITION.name]));
  appendCamofoxTool(m, new Set([CAMOFOX_TOOL_DEFINITION.name]));
  assert.equal(m.result.tools.length, 1);
});

test('returns a direct read, cleans session, never touches proxy for successful pages', async t => {
  const calls = stub(t, 200, 'A complete public page with main content.');
  const result = await callCamofoxTool({ url: 'https://5e.tools/adventure.html#kftgv', maxChars: 1000 }, setup);
  const payload = JSON.parse(result.content[0].text);
  assert.equal(payload.engine, 'camofox-direct');
  assert.equal(payload.proxyAttempted, false);
  assert.equal(payload.snapshot, 'A complete public page with main content.');
  assert.equal(calls.length, 3);
  assert.equal(calls[0].auth, 'Bearer ' + 'a'.repeat(64));
  assert.ok(calls.every(c => c.redirect === 'error'));
  assert.match(calls[2].url, /\/sessions\/firecrawl-read-/);
});

test('a 403 on 5e.tools takes a fresh isolated proxy session', async t => {
  const calls = stub(t, 403, 'Access denied', 'Golden Vault content loaded.');
  const result = await callCamofoxTool({ url: 'https://5e.tools/adventure.html#kftgv' }, setup);
  const payload = JSON.parse(result.content[0].text);
  assert.equal(payload.engine, 'camofox-webshare');
  assert.equal(payload.directBlocked, true);
  assert.equal(payload.snapshot, 'Golden Vault content loaded.');
  assert.equal(calls.filter(c => c.method === 'POST').length, 2);
  assert.equal(calls.filter(c => c.method === 'DELETE').length, 2);
});

test('a Cloudflare HTTP 200 challenge can trigger allowlisted fallback', async t => {
  stub(t, 200, 'Just a moment... checking your browser', 'Actual page');
  const result = await callCamofoxTool({ url: 'https://5e.tools/adventure.html#kftgv' }, setup);
  assert.equal(JSON.parse(result.content[0].text).engine, 'camofox-webshare');
});

test('a block on unrelated hosts does not leak through rotating proxy', async t => {
  const calls = stub(t, 403, 'Access denied');
  const result = await callCamofoxTool({ url: 'https://example.com' }, setup);
  assert.equal(JSON.parse(result.content[0].text).proxyAttempted, false);
  assert.equal(calls.filter(c => c.method === 'POST').length, 1);
});

test('invalid URL is rejected before any HTTP request', async t => {
  const old = globalThis.fetch, calls = [];
  t.after(() => { globalThis.fetch = old; });
  globalThis.fetch = async (...args) => { calls.push(args); throw Error('unexpected'); };
  const result = await callCamofoxTool({ url: 'file:///etc/passwd' }, setup);
  assert.equal(result.isError, true);
  assert.equal(calls.length, 0);
});

test('refuses untrusted upstreams before sending the bearer token', async t => {
  const calls = stub(t, 200, 'Public content');
  for (const settings of [
    { ...setup, directUrl: 'http://example.com:9377' },
    { ...setup, proxyUrl: 'http://camofox-research-proxy.example.com:9377' },
    { ...setup, directUrl: 'http://user@camofox-research:9377' },
    { ...setup, directUrl: 'http://camofox-research:9378' },
    { ...setup, directUrl: 'http://camofox-research:9377/other' },
    { ...setup, proxyUrl: 'http://camofox-research:9377' },
  ]) {
    const result = await callCamofoxTool({ url: 'https://example.com' }, settings);
    assert.equal(result.isError, true);
  }
  assert.equal(calls.length, 0);
});

// Mirrors camofox-browser lib/snapshot.js windowSnapshot (80,000-char window, 5,000-char tail).
function camofoxWindow(yaml, offset) {
  const total = yaml.length;
  if (total <= 80000) return { snapshot: yaml, truncated: false, totalChars: total };
  const budget = 80000 - 5000 - 200, start = Math.min(Math.max(0, offset), total - 5000);
  const hasMore = start + budget < total - 5000;
  return { snapshot: yaml.slice(start, start + budget) + (hasMore ? '\n[... truncated ...]\n' : '\n') + yaml.slice(-5000),
    truncated: true, totalChars: total, hasMore, nextOffset: hasMore ? start + budget : null };
}
function windowedStub(t, page) {
  const old = globalThis.fetch;
  t.after(() => { globalThis.fetch = old; });
  globalThis.fetch = async (url, opts) => {
    if (opts.method === 'POST') return new Response(JSON.stringify({ tabId: 'tab_abc', httpStatus: 200 }), { status: 200 });
    if (opts.method === 'DELETE') return new Response('{}', { status: 200 });
    return new Response(JSON.stringify(camofoxWindow(page, Number(new URL(url).searchParams.get('offset')) || 0)), { status: 200 });
  };
}
async function readAll(url, maxChars) {
  let text = '', offset = 0, calls = 0;
  while (offset !== null && calls++ < 200) {
    const p = JSON.parse((await callCamofoxTool({ url, maxChars, offset }, setup)).content[0].text);
    assert.equal(p.offset, offset);
    text += p.snapshot;
    assert.equal(p.truncated, p.nextOffset !== null);
    offset = p.nextOffset;
  }
  return text;
}

test('offset pages through a long page without gaps, overlaps, the repeated tail or element refs', async t => {
  const page = Array.from({ length: 30000 }, (_, i) => `- link "${i.toString(36)}" [e${i}]:\n`).join('');
  const expected = page.replace(/ \[e\d+\]/g, '');
  assert.ok(page.length > 3 * 80000);
  windowedStub(t, page);
  assert.equal(await readAll('https://5e.tools/adventure.html#kftgv,1', 30000), expected);
  assert.equal(await readAll('https://5e.tools/adventure.html#kftgv,1', 7000), expected);
});

test('an unexpected Camoufox window size fails closed instead of returning wrong text', async t => {
  const old = globalThis.fetch;
  t.after(() => { globalThis.fetch = old; });
  globalThis.fetch = async (url, opts) => {
    if (opts.method === 'POST') return new Response(JSON.stringify({ tabId: 'tab_abc', httpStatus: 200 }), { status: 200 });
    if (opts.method === 'DELETE') return new Response('{}', { status: 200 });
    return new Response(JSON.stringify({ snapshot: 'x'.repeat(60000), truncated: true, totalChars: 200000, nextOffset: 50000 }), { status: 200 });
  };
  const r = await callCamofoxTool({ url: 'https://example.com/long' }, setup);
  assert.equal(r.isError, true);
  assert.match(r.content[0].text, /unexpected/);
});

test('offset pages through a short page and past the end returns nothing more', async t => {
  const page = 'Short public chapter text. '.repeat(200);
  windowedStub(t, page);
  assert.equal(await readAll('https://example.com/a', 1000), page);
  const p = JSON.parse((await callCamofoxTool({ url: 'https://example.com/a', offset: page.length + 5 }, setup)).content[0].text);
  assert.equal(p.snapshot, '');
  assert.equal(p.nextOffset, null);
});

test('local clients call the loopback service route and get its tool result unchanged', async t => {
  const old = globalThis.fetch, calls = [];
  t.after(() => { globalThis.fetch = old; });
  const served = { content: [{ type: 'text', text: '{"snapshot":"x","nextOffset":null}' }] };
  globalThis.fetch = async (url, opts) => { calls.push({ url: String(url), body: JSON.parse(opts.body) });
    return new Response(JSON.stringify(served), { status: 200 }); };
  const r = await callCamofoxToolViaService('http://127.0.0.1:3010/', { url: 'https://5e.tools/a', offset: 30000, extra: 'dropped' });
  assert.deepEqual(r, served);
  assert.equal(calls[0].url, 'http://127.0.0.1:3010/camofox-read');
  assert.deepEqual(calls[0].body, { url: 'https://5e.tools/a', offset: 30000 });
  globalThis.fetch = async () => new Response('{"error":"Private or local network target"}', { status: 400 });
  const refused = await callCamofoxToolViaService('http://127.0.0.1:3010', { url: 'http://10.0.0.1/' });
  assert.equal(refused.isError, true);
  assert.match(refused.content[0].text, /Private or local/);
});

test('a 503 or 410 while Camoufox restarts its browser gets one retry in a fresh session', async t => {
  const old = globalThis.fetch, posts = [], deletes = [];
  t.after(() => { globalThis.fetch = old; });
  let failures = 1;
  globalThis.fetch = async (url, opts) => {
    if (opts.method === 'POST') {
      posts.push(JSON.parse(opts.body).userId);
      if (failures-- > 0) return new Response('{"error":"browser closed"}', { status: 503 });
      return new Response(JSON.stringify({ tabId: 'tab_abc', httpStatus: 200 }), { status: 200 });
    }
    if (opts.method === 'DELETE') { deletes.push(String(url)); return new Response('{}', { status: 200 }); }
    return new Response(JSON.stringify({ snapshot: 'A complete public page with main content.' }), { status: 200 });
  };
  const p = JSON.parse((await callCamofoxTool({ url: 'https://example.com' }, setup)).content[0].text);
  assert.equal(p.snapshot, 'A complete public page with main content.');
  assert.equal(posts.length, 2);
  assert.notEqual(posts[0], posts[1]);
  assert.equal(deletes.length, 2);
  failures = 5;
  const r = await callCamofoxTool({ url: 'https://example.com' }, setup);
  assert.equal(r.isError, true);
});
