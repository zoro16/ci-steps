import { test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { server } from '../index.js';

test('serves JSON over HTTP', async () => {
  const s = server().listen(0);
  await once(s, 'listening');
  try {
    const res = await fetch(`http://127.0.0.1:${s.address().port}/hello`);
    assert.deepEqual(await res.json(), { ok: true, path: '/hello' });
  } finally {
    s.close();
  }
});
