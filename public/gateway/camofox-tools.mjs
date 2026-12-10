// Read-only, one-shot Camoufox fallback for public pages that Chromium cannot render.
// Independent, short-lived sessions. Never imports cookies, runs arbitrary JS or accesses IR's browser sessions.
import fs from 'node:fs';
import crypto from 'node:crypto';

export const CAMOFOX_TOOL_DEFINITION = {
  name: 'firecrawl_camofox_read',
  description: 'Read a public webpage through a dedicated isolated Camoufox browser. Tries direct first, with an optional allowlisted rotating-Webshare fallback on verified block/challenge pages. Read-only, no credentials, browser interactions or persistent sessions. Long pages: when nextOffset is not null, call again with offset=nextOffset to read on. Each call renders the page afresh; element refs are stripped so offsets stay nearly stable (a few chars can differ between renders).',
  inputSchema: {
    type: 'object', additionalProperties: false,
    properties: {
      url: { type: 'string', minLength: 8, maxLength: 8192 },
      maxChars: { type: 'integer', minimum: 1000, maximum: 30000, default: 12000 },
      offset: { type: 'integer', minimum: 0, maximum: 10000000, default: 0 },
    },
    required: ['url'],
  },
};
export const isCamofoxTool = name => name === CAMOFOX_TOOL_DEFINITION.name;

export function appendCamofoxTool(message, allowedTools) {
  if (!Array.isArray(message?.result?.tools)) return message;
  if (allowedTools && !allowedTools.has(CAMOFOX_TOOL_DEFINITION.name)) return message;
  if (!message.result.tools.some(x => x.name === CAMOFOX_TOOL_DEFINITION.name))
    message.result.tools.push(structuredClone(CAMOFOX_TOOL_DEFINITION));
  return message;
}

const result = (payload, isError = false) => ({
  content: [{ type: 'text', text: JSON.stringify(payload) }],
  ...(isError ? { isError: true } : {}),
});
const cleanError = e => String(e?.message || e || 'Camofox error').slice(0, 300);
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
function safeUrl(raw) {
  const url = new URL(String(raw));
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password || !url.hostname)
    throw new Error('Only credential-free HTTP(S) URLs are permitted');
  return url;
}
function hostAllowed(host, csv) {
  const h = host.toLowerCase().replace(/\.$/, '');
  return csv.split(',').map(s => s.trim().toLowerCase()).filter(Boolean)
    .some(part => h === part || h.endsWith('.' + part));
}
function isChallenge(snap, status, url) {
  if ([403, 429].includes(Number(status))) return true;
  const text = String(snap || '');
  if (/Just a moment|verify you are human|checking your browser|cf-challenge|attention required.*cloudflare|security check.*cloudflare/i.test(text)) return true;
  // 5e.tools ships a large SPA skeleton even when the requested chapter never loads.
  return (url.hostname === '5e.tools' || url.hostname.endsWith('.5e.tools')) && /Loading\.\.\./i.test(text) && !/Brimstone Hold|Fire and Darkness|Book of Vile Darkness/i.test(text);
}
function trustedSidecarBase(raw, expectedHost) {
  const url = new URL(String(raw));
  if (url.protocol !== 'http:' || url.hostname !== expectedHost || url.port !== '9377' ||
      url.username || url.password || url.pathname !== '/' || url.search || url.hash)
    throw new Error('Invalid isolated Camoufox upstream');
  return url.origin;
}
async function call(base, key, method, path, body, timeout = 20000) {
  const response = await fetch(base + path, {
    method,
    redirect: 'error',
    headers: { authorization: 'Bearer ' + key, ...(body ? { 'content-type': 'application/json' } : {}) },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(timeout),
  });
  if (!response.ok) throw new Error('Camoufox upstream HTTP ' + response.status);
  const text = await response.text();
  if (text.length > 200000) throw new Error('Camoufox response is too large');
  return text ? JSON.parse(text) : {};
}
// Camofox serves a snapshot over 80,000 chars as windows of 74,800 chars from an offset (clamped to
// total - 5,000) plus the page's last 5,000 chars (camofox-browser lib/snapshot.js).
const CAMOFOX_WINDOW_CHARS = 74800;
const CAMOFOX_TAIL_CHARS = 5000;
const MAX_PAGE_CHARS = 1500000;
async function wholeSnapshot(base, key, snapshotPath, page, snapshot) {
  const total = Number.isInteger(page?.totalChars) ? page.totalChars : snapshot.length;
  if (page?.truncated !== true) return snapshot;
  if (page.nextOffset !== CAMOFOX_WINDOW_CHARS || total > MAX_PAGE_CHARS)
    throw new Error('Camoufox snapshot window is unexpected or the page is too large');
  let whole = snapshot.slice(0, CAMOFOX_WINDOW_CHARS);
  while (whole.length < total) {
    const windowed = await call(base, key, 'GET', snapshotPath + '&offset=' + whole.length, undefined, 12000);
    const from = whole.length - Math.min(whole.length, total - CAMOFOX_TAIL_CHARS);
    const piece = String(windowed?.snapshot || '').slice(from, from + Math.min(CAMOFOX_WINDOW_CHARS, total - whole.length));
    if (!piece) throw new Error('Camoufox returned an empty snapshot window');
    whole += piece;
  }
  return whole;
}
// Camofox restarts an idle browser under memory pressure; a read landing in that gap gets 410/503.
// One retry in a fresh session (the failed one is already deleted).
async function readWithRetry(base, key, target, maxChars, offset, wait = sleep) {
  try { return await openAndRead(base, key, target, maxChars, offset, wait); }
  catch (error) {
    if (!/HTTP (410|503)$/.test(String(error?.message))) throw error;
    await wait(2000);
    return openAndRead(base, key, target, maxChars, offset, wait);
  }
}
async function openAndRead(base, key, target, maxChars, offset, wait = sleep) {
  const userId = 'firecrawl-read-' + crypto.randomUUID();
  try {
    const tab = await call(base, key, 'POST', '/tabs', { userId, sessionKey: 'one-shot', url: target.href, trace: false }, 35000);
    if (!tab?.tabId || !/^[a-zA-Z0-9_-]{1,160}$/.test(String(tab.tabId))) throw new Error('Camoufox did not return a valid tabId');
    const snapshotPath = '/tabs/' + encodeURIComponent(tab.tabId) + '/snapshot?userId=' + encodeURIComponent(userId);
    let page = {}, snapshot = '';
    for (let attempt = 0; attempt < 3; attempt++) {
      if (attempt) await wait(1500);
      page = await call(base, key, 'GET', snapshotPath, undefined, 12000);
      snapshot = String(page?.snapshot || page?.text || '');
      if (snapshot.length > 30 && !isChallenge(snapshot, tab.httpStatus, target)) break;
    }
    // Element refs ([e12]) vary between renders and would move offsets; a read-only tool has no use for them.
    const whole = (await wholeSnapshot(base, key, snapshotPath, page, snapshot)).replace(/ \[e\d+\]/g, '');
    const total = whole.length;
    const text = whole.slice(offset, offset + maxChars);
    const end = offset + text.length;
    return {
      url: target.href, targetStatus: Number(tab.httpStatus) || null,
      snapshot: text, offset, totalChars: total,
      nextOffset: end < total ? end : null,
      truncated: end < total,
      blocked: isChallenge(snapshot, tab.httpStatus, target),
    };
  } finally {
    try { await call(base, key, 'DELETE', '/sessions/' + encodeURIComponent(userId), undefined, 5000); } catch { /* cleanup best effort */ }
  }
}

// Local clients have no route to the sidecars; the loopback browser-session-service holds the key and calls them.
export async function callCamofoxToolViaService(baseUrl, args = {}) {
  try {
    const response = await fetch(String(baseUrl || '').replace(/\/+$/, '') + '/camofox-read', {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ url: args.url, maxChars: args.maxChars, offset: args.offset }),
      signal: AbortSignal.timeout(200000), // direct plus proxy attempt, each up to ~90 s
    });
    const payload = await response.json().catch(() => ({}));
    if (!response.ok) return result({ error: cleanError(payload?.error || 'browser service HTTP ' + response.status) }, true);
    return Array.isArray(payload?.content) ? payload : result({ error: 'invalid Camoufox read response' }, true);
  } catch (error) {
    return result({ error: 'Camoufox read unavailable: ' + cleanError(error) }, true);
  }
}

export async function callCamofoxTool(args = {}, settings = {}) {
  let target;
  try { target = safeUrl(args.url); } catch { return result({ error: 'invalid public URL' }, true); }
  const maxChars = Math.min(30000, Math.max(1000, Number.isInteger(args.maxChars) ? args.maxChars : 12000));
  const offset = Math.min(10000000, Math.max(0, Number.isInteger(args.offset) ? args.offset : 0));
  let direct, proxy;
  try {
    direct = trustedSidecarBase(settings.directUrl || process.env.CAMOFOX_RESEARCH_URL || 'http://camofox-research:9377', 'camofox-research');
    proxy = trustedSidecarBase(settings.proxyUrl || process.env.CAMOFOX_RESEARCH_PROXY_URL || 'http://camofox-research-proxy:9377', 'camofox-research-proxy');
  } catch {
    return result({ error: 'invalid isolated Camoufox upstream configuration' }, true);
  }
  const hosts = settings.proxyHosts || process.env.CAMOFOX_RESEARCH_PROXY_HOSTS || '5e.tools';
  let key;
  try {
    key = settings.accessKey || fs.readFileSync(settings.keyPath || '/run/camofox-research-secrets/access_key', 'utf8').trim();
    if (key.length < 32) throw new Error('no key');
  } catch {
    return result({ error: 'isolated Camoufox research browser is not configured' }, true);
  }
  let directPage;
  try { directPage = await readWithRetry(direct, key, target, maxChars, offset, settings.wait); }
  catch (error) { return result({ error: 'direct Camoufox unavailable: ' + cleanError(error) }, true); }
  if (!directPage.blocked || !hostAllowed(target.hostname, hosts))
    return result({ ...directPage, engine: 'camofox-direct', proxyAttempted: false });
  try {
    const proxyPage = await readWithRetry(proxy, key, target, maxChars, offset, settings.wait);
    return result({ ...proxyPage, engine: 'camofox-webshare', proxyAttempted: true,
      directBlocked: true });
  } catch {
    return result({ ...directPage, engine: 'camofox-direct', proxyAttempted: true,
      proxyUnavailable: true });
  }
}
