#!/usr/bin/env node
// Local MCP server over HTTP for the connectors selftest (two-level tools: projects -> meetings -> minutes).
// Usage: node scripts/mcp-stub.cjs <port> <api-key>
const http = require('http');
const [port, key] = [Number(process.argv[2] || 18931), process.argv[3] || 'stub-key'];
const str = { type: 'string' };
const tools = [
  { name: 'list_projects', description: 'Projects', inputSchema: { type: 'object', properties: {} } },
  { name: 'recent_meetings', description: 'Recent meetings of a project', inputSchema: { type: 'object', properties: { project_id: str, limit: { type: 'integer' } }, required: ['project_id'] } },
  { name: 'meeting_minutes', description: 'Minutes of a meeting', inputSchema: { type: 'object', properties: { meeting_id: str }, required: ['meeting_id'] } },
];
const meetings = { p1: [['m1', 'Kick-off', '2026-11-01T09:00:00'], ['m2', 'Design review', '2026-11-05T14:00:00']], p2: [['m3', 'Retro', '2026-11-08T10:00:00']] };
const text = (v) => ({ content: [{ type: 'text', text: JSON.stringify(v) }] });
function call(name, a) {
  if (name === 'list_projects') return text([{ project_id: 'p1', name: 'Alpha' }, { project_id: 'p2', name: 'Beta' }]);
  if (name === 'recent_meetings') return text((meetings[a.project_id] || []).map(([id, title, held_at]) => ({ meeting_id: id, title, held_at, has_minutes: true })));
  if (name === 'meeting_minutes') return text({ minutes: `# Minutes ${a.meeting_id}\n\n- decided` });
  return { isError: true, content: [{ type: 'text', text: 'unknown tool' }] };
}
http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    if (req.headers.authorization !== `Bearer ${key}`) { res.writeHead(401).end(); return; }
    const m = JSON.parse(body || '{}');
    const result = { initialize: () => ({ protocolVersion: '2025-03-26', capabilities: { tools: {} }, serverInfo: { name: 'stub', version: '0' } }),
      'tools/list': () => ({ tools }), 'tools/call': () => call(m.params.name, m.params.arguments || {}) }[m.method];
    if (m.id === undefined || !result) { res.writeHead(202).end(); return; }
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: result() }));
  });
}).listen(port, '127.0.0.1', () => console.error(`mcp-stub on ${port}`));
