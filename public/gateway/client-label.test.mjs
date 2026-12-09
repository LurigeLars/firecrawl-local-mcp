import assert from 'node:assert/strict';
import test from 'node:test';
import { clientLabel } from './policy.mjs';

test('labels a 2025 initialize from clientInfo', () => {
  const msg = { method: 'initialize', params: { protocolVersion: '2025-11-25', clientInfo: { name: 'codex', version: '1.2' } } };
  assert.equal(clientLabel(msg, { 'user-agent': 'node' }), 'client=codex/1.2 protocol=2025-11-25 ua=node');
});

test('labels a 2026-07-28 request from its _meta envelope and header', () => {
  const msg = { method: 'server/discover', params: { _meta: { 'io.modelcontextprotocol/clientInfo': { name: 'claude-code' } } } };
  assert.equal(clientLabel(msg, { 'mcp-protocol-version': '2026-07-28' }), 'client=claude-code protocol=2026-07-28 ua=-');
});

test('strips control characters and skips anonymous requests', () => {
  assert.equal(clientLabel({ params: { clientInfo: { name: 'a\nb\u001b[31m' } } }), 'client=ab[31m protocol=- ua=-');
  assert.equal(clientLabel({ method: 'tools/list' }), null);
});
