// Public gatekeeper in front of firecrawl-mcp (HTTP stream mode).
// Security-critical code copied across eight repos: the Cloudflare Access JWT/JWKS check, the rate
// limit and the header stripping. Copies: public/gateway/gateway.mjs in LurigeLars/Docker-MCP,
// gdrive-mcp, yfinance-mcp, firecrawl-local-mcp, InfluencerResearch, avanza-mcp and
// Desktop-tradingview-mcp, plus deploy/local-gateway/public/gateway.mjs in github-mcp-server.
// Make a security fix in every copy.

import http from 'node:http';
import crypto from 'node:crypto';
import { createToolUsageStore, createUsageTracker, appendUsageTool, isUsageCall, usageResult } from './tool-usage.mjs';
import {
  parseAllowedTools,
  checkRequest,
  urlSafetyReason,
  wantsCompactResult,
  rememberCrawlRequest,
  rewriteResponse,
  rpcError as rpcErrorMsg,
  rpcToolError,
  clientLabel,
} from './policy.mjs';
import { appendBrowserTools, callBrowserTool, isBrowserTool } from './browser-tools.mjs';
import { appendCamofoxTool, callCamofoxTool, isCamofoxTool } from './camofox-tools.mjs';

const UPSTREAM_HOST = process.env.UPSTREAM_HOST ?? 'mcp',
  UPSTREAM_PORT = Number(process.env.UPSTREAM_PORT ?? 3000),
  UPSTREAM_PATH = process.env.UPSTREAM_PATH ?? '/mcp',
  PORT = Number(process.env.PORT ?? 8080),
  RATE_PER_MIN = Number(process.env.RATE_PER_MIN ?? 120),
  MAX_BODY = 256 * 1024;
const ALLOWED_TOOLS = parseAllowedTools(process.env.ALLOWED_TOOLS);
const usageStore=createToolUsageStore({
  root:process.env.FIRECRAWL_TOOL_USAGE_DIR||'/var/lib/firecrawl-tool-usage',
  enabled:process.env.FIRECRAWL_MCP_TOOL_USAGE!=='off'&&!process.env.NODE_TEST_CONTEXT,
});
for(const name of ALLOWED_TOOLS)usageStore.register(name);
process.once('exit',()=>usageStore.flush());
const BROWSER_SERVICE_URL = process.env.BROWSER_SERVICE_URL ?? 'http://browser-session-service:3010';
const ACCESS_TEAM_DOMAIN = process.env.ACCESS_TEAM_DOMAIN ?? '',
  ACCESS_AUD = process.env.ACCESS_AUD ?? '',
  ACCESS_EMAILS = new Set(
    (process.env.ACCESS_ALLOWED_EMAILS ?? '')
      .split(',')
      .map(s => s.trim().toLowerCase())
      .filter(Boolean),
  );
if (!/^[a-z0-9-]+\.cloudflareaccess\.com$/i.test(ACCESS_TEAM_DOMAIN)) {
  console.error(
    'ACCESS_TEAM_DOMAIN must be a Cloudflare Access team domain (*.cloudflareaccess.com); refusing to start',
  );
  process.exit(1);
}
if (!ACCESS_AUD || ACCESS_AUD.length > 512 || /\s/.test(ACCESS_AUD)) {
  console.error('ACCESS_AUD is required and must be a single non-whitespace audience value; refusing to start');
  process.exit(1);
}
if (ACCESS_EMAILS.size === 0) {
  console.error('ACCESS_ALLOWED_EMAILS must contain at least one address; refusing to start');
  process.exit(1);
}
const ACCESS_ISSUER = `https://${ACCESS_TEAM_DOMAIN}`,
  jwks = { keys: new Map(), fetchedAt: 0 };
async function accessKey(kid) {
  const stale = Date.now() - jwks.fetchedAt > 3_600_000,
    canRefresh = Date.now() - jwks.fetchedAt > 30_000;
  if ((stale || !jwks.keys.has(kid)) && canRefresh) {
    jwks.fetchedAt = Date.now();
    const r = await fetch(`${ACCESS_ISSUER}/cdn-cgi/access/certs`, { signal: AbortSignal.timeout(5000) });
    if (!r.ok) throw new Error(`certs HTTP ${r.status}`);
    const { keys = [] } = await r.json();
    jwks.keys = new Map(keys.map(k => [k.kid, crypto.createPublicKey({ key: k, format: 'jwk' })]));
  }
  return jwks.keys.get(kid);
}
const b64json = s => JSON.parse(Buffer.from(s, 'base64url').toString('utf8'));
async function verifyAccessJwt(token) {
  const parts = (token ?? '').split('.');
  if (parts.length !== 3) return { ok: false };
  try {
    const header = b64json(parts[0]),
      claims = b64json(parts[1]);
    if (header.alg !== 'RS256') return { ok: false };
    const key = await accessKey(header.kid);
    if (!key) return { ok: false };
    if (!crypto.verify('RSA-SHA256', Buffer.from(`${parts[0]}.${parts[1]}`), key, Buffer.from(parts[2], 'base64url')))
      return { ok: false };
    const now = Date.now() / 1000,
      aud = [claims.aud].flat();
    if (
      !aud.includes(ACCESS_AUD) ||
      claims.iss !== ACCESS_ISSUER ||
      typeof claims.exp !== 'number' ||
      claims.exp < now - 30 ||
      (typeof claims.nbf === 'number' && claims.nbf > now + 30)
    )
      return { ok: false };
    const email = String(claims.email ?? '').toLowerCase();
    if (!ACCESS_EMAILS.has(email)) return { ok: false };
    return { ok: true, email };
  } catch {
    return { ok: false };
  }
}
function pathAllowed(url) {
  return (url ?? '').split('?')[0] === '/mcp';
}
// Logs each distinct client once, to see which client sends which protocol version.
const seenClients = new Set();
function logClient(msg, headers) {
  // clientLabel already keeps printable ASCII only; the explicit newline strip marks the log sink as safe.
  const label = clientLabel(msg, headers)?.replace(/[\r\n]/g, '');
  if (!label || seenClients.has(label) || seenClients.size >= 200) return;
  seenClients.add(label);
  console.log(label);
}
const windows = new Map();
function rateLimited(key) {
  const now = Date.now(),
    w = windows.get(key);
  if (!w || now - w.start >= 60_000) {
    windows.set(key, { start: now, count: 1 });
    return false;
  }
  return ++w.count > RATE_PER_MIN;
}
setInterval(() => {
  const now = Date.now();
  for (const [k, w] of windows) if (now - w.start >= 60_000) windows.delete(k);
}, 60_000).unref();
function send(res, status, body = '') {
  res.writeHead(status, { 'content-type': 'text/plain', 'cache-control': 'no-store' });
  res.end(body);
}
function sendJson(res, obj) {
  res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
  res.end(JSON.stringify(obj));
}
const rewriteGatewayResponse = (msg, ctx) => {
  ctx.usage?.observe(msg);
  return appendUsageTool(appendCamofoxTool(appendBrowserTools(rewriteResponse(msg, ctx), ALLOWED_TOOLS), ALLOWED_TOOLS),ALLOWED_TOOLS);
};
const rewriteJsonText = (text, ctx) => {
  try {
    const parsed = JSON.parse(text);
    return JSON.stringify(
      Array.isArray(parsed) ? parsed.map(m => rewriteGatewayResponse(m, ctx)) : rewriteGatewayResponse(parsed, ctx),
    );
  } catch {
    return text;
  }
};
const rewriteSseLine = (line, ctx) => {
  if (!line.startsWith('data:')) return line;
  const rewritten = rewriteJsonText(line.slice(5), ctx);
  return rewritten === line.slice(5) ? line : `data: ${rewritten}`;
};
function forward(req, res, body, ctx) {
  const headers = { ...req.headers, host: `${UPSTREAM_HOST}:${UPSTREAM_PORT}` };
  for (const h of [
    'content-length',
    'authorization',
    'x-api-key',
    'x-firecrawl-api-key',
    'cf-access-jwt-assertion',
    'cookie',
    'x-forwarded-for',
    'x-forwarded-host',
    'x-forwarded-proto',
    'origin',
    'referer',
  ])
    delete headers[h];
  if (body) headers['content-length'] = String(body.length);
  const up = http.request(
    { host: UPSTREAM_HOST, port: UPSTREAM_PORT, method: req.method, path: UPSTREAM_PATH, headers },
    upRes => {
      if (!ctx) {
        res.writeHead(upRes.statusCode ?? 502, upRes.headers);
        upRes.pipe(res);
        return;
      }
      const responseHeaders = { ...upRes.headers };
      if((upRes.statusCode??502)>=400)ctx.usage?.finish(upRes.statusCode===429?'RATE_LIMIT':'HTTP_ERROR');
      delete responseHeaders['content-length'];
      if ((upRes.headers['content-type'] ?? '').includes('text/event-stream')) {
        res.writeHead(upRes.statusCode ?? 502, responseHeaders);
        let pending = '';
        upRes.setEncoding('utf8');
        upRes.on('data', chunk => {
          pending += chunk;
          const lines = pending.split('\n');
          pending = lines.pop();
          if (lines.length) res.write(lines.map(l => rewriteSseLine(l, ctx)).join('\n') + '\n');
        });
        upRes.on('end', () => {
          const tail=pending?rewriteSseLine(pending,ctx):undefined;
          ctx.usage?.finish();res.end(tail);
        });
        return;
      }
      const chunks = [];
      upRes.on('data', c => chunks.push(c));
      upRes.on('end', () => {
        const out = Buffer.from(rewriteJsonText(Buffer.concat(chunks).toString('utf8'), ctx));
        ctx.usage?.finish();
        delete responseHeaders['transfer-encoding'];
        responseHeaders['content-length'] = String(out.length);
        res.writeHead(upRes.statusCode ?? 502, responseHeaders);
        res.end(out);
      });
    },
  );
  up.on('error', () => {
    ctx?.usage?.finish('UPSTREAM_ERROR');
    console.warn('upstream error');
    if (!res.headersSent) send(res, 502, 'upstream unavailable');
    else res.destroy();
  });
  res.on('close', () => {
    if (!res.writableFinished){ctx?.usage?.finish('ABORTED');up.destroy();}
  });
  up.end(body);
}
http
  .createServer(async (req, res) => {
    if (req.method === 'GET' && req.url === '/healthz') return send(res, 200, 'ok');
    if (!pathAllowed(req.url)) return send(res, 404);
    const v = await verifyAccessJwt(req.headers['cf-access-jwt-assertion']);
    if (!v.ok) {
      console.warn('access denied');
      return send(res, 403, 'forbidden');
    }
    const identity = v.email;
    if (rateLimited(identity)) return send(res, 429, 'rate limited');
    if (!['GET', 'POST', 'DELETE'].includes(req.method ?? '')) return send(res, 405, 'method not allowed');
    if (req.method !== 'POST') return forward(req, res, null, null);
    const chunks = [];
    let size = 0;
    req.on('data', c => {
      size += c.length;
      if (size > MAX_BODY) {
        send(res, 413);
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on('end', async () => {
      if (size > MAX_BODY) return;
      const body = Buffer.concat(chunks);
      let msgs;
      try {
        msgs = [JSON.parse(body.toString('utf8'))].flat();
      } catch {
        return send(res, 400, 'invalid json');
      }
      for (const m of msgs) logClient(m, req.headers);
      const usageCalls=msgs.filter(isUsageCall);
      if(usageCalls.length){
        const m=usageCalls[0];
        if(msgs.length!==1||!ALLOWED_TOOLS.has('tool_usage'))
          return sendJson(res,rpcErrorMsg(m.id,'Tool usage requires one allowed tool call.'));
        return sendJson(res,usageResult(m,usageStore,'public_gateway'));
      }
      const usage=createUsageTracker(usageStore,ALLOWED_TOOLS);
      const browserCalls = msgs.filter(m => m?.method === 'tools/call' && (isBrowserTool(m.params?.name) || isCamofoxTool(m.params?.name)));
      if (browserCalls.length) {
        if (msgs.length !== 1)
          return sendJson(
            res,
            rpcErrorMsg(browserCalls[0]?.id, 'Browser tools cannot be batched with other JSON-RPC messages.'),
          );
        const m = browserCalls[0],
          verdict = checkRequest(m, ALLOWED_TOOLS);
        if (verdict.error) return sendJson(res, rpcErrorMsg(m.id, verdict.error));
        if (verdict.toolError) return sendJson(res, rpcToolError(m.id, verdict.toolError));
        const urlCheck = isCamofoxTool(m.params?.name) ? await urlSafetyReason(m.params) : null;
        if (urlCheck) return sendJson(res, rpcToolError(m.id, urlCheck));
        usage.start(m);
        try{
          const result = isCamofoxTool(m.params?.name)
            ? await callCamofoxTool(m.params?.arguments ?? {})
            : await callBrowserTool(BROWSER_SERVICE_URL, m.params?.name, m.params?.arguments ?? {});
          const response={jsonrpc:'2.0',id:m.id??null,result};
          usage.observe(response);
          return sendJson(res,response);
        }finally{usage.finish('UPSTREAM_ERROR');}
      }
      let needsRewrite = false;
      const compactIds = new Set(),
        crawlRequests = new Map();
      for (const m of msgs) {
        if (m?.method === 'tools/list' || m?.method === 'initialize' || m?.method === 'server/discover') needsRewrite = true;
        const verdict = checkRequest(m, ALLOWED_TOOLS);
        if (verdict.error) return sendJson(res, rpcErrorMsg(m.id, verdict.error));
        if (verdict.toolError) return sendJson(res, rpcToolError(m.id, verdict.toolError));
        const safetyReason = await urlSafetyReason(m.params);
        if (safetyReason) return sendJson(res, rpcToolError(m.id, safetyReason));
        if (m?.method === 'tools/call') {
          needsRewrite = true;
          if (wantsCompactResult(m.params)) compactIds.add(m.id);
        }
        if (rememberCrawlRequest(m, crawlRequests)) needsRewrite = true;
      }
      for(const m of msgs)usage.start(m);
      forward(req, res, body, needsRewrite ? { allowedTools: ALLOWED_TOOLS, compactIds, crawlRequests, usage } : null);
    });
  })
  .listen(PORT, '0.0.0.0', () => console.log(`gateway listening on ${PORT}; Cloudflare Access required`));
