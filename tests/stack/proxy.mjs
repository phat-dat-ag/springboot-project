import { createServer } from 'node:http';
import { createHash } from 'node:crypto';
const controls = new Map();
const records = new Map();
createServer(async (req, res) => {
  try {
    if (req.url === '/__ready' && req.method === 'GET') {
      res.writeHead(204).end();
      return;
    }
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks);
    if (req.url === '/__fe7' && req.method === 'POST') {
      const { path, arm } = JSON.parse(body);
      if (arm) controls.set(path, true);
      const entries = records.get(path) ?? [];
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(entries.map(entry => ({ status: entry.status, dropped: entry.dropped,
        matchesFirst: entry.fingerprint === entries[0].fingerprint }))));
      return;
    }
    const headers = new Headers(req.headers);
    headers.delete('host'); headers.delete('connection');
    const upstream = await fetch('http://hospital-gateway-api:8080' + req.url,
      { method: req.method, headers, ...(body.length ? { body } : {}) });
    const result = Buffer.from(await upstream.arrayBuffer());
    if (req.method === 'POST' && /\/(settlement|sale)$/.test(req.url)) {
      const dropped = upstream.status === 201 && controls.delete(req.url);
      const entries = records.get(req.url) ?? [];
      const fingerprint = createHash('sha256').update(body).digest('hex');
      entries.push({ status: upstream.status, dropped, fingerprint });
      records.set(req.url, entries);
      if (dropped) { res.destroy(); return; }
    }
    res.writeHead(upstream.status, Object.fromEntries([...upstream.headers].filter(
      ([key]) => !['content-encoding', 'content-length', 'transfer-encoding', 'connection'].includes(key))));
    res.end(result);
  } catch { res.destroy(); }
}).listen(3000, '0.0.0.0');
