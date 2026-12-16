import { createServer } from 'node:http';

export const add = (a, b) => a + b;

export const server = () =>
  createServer((req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ ok: true, path: req.url }));
  });
