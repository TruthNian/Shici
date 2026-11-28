import test from 'node:test';
import assert from 'node:assert/strict';
import worker, { PROTOCOL } from '../worker.js';

async function capture(operation) {
  const lines = [], original = console.error;
  console.error = (...args) => lines.push(args);
  try { return { result: await operation(), lines }; }
  finally { console.error = original; }
}
const secret = 'synthetic-private-error-marker';
const token = 'synthetic_token_marker_'.repeat(3);
const request = (path = '/v1/events') => new Request('https://isolated.test' + path + '?private=synthetic-url-marker', {
  method: path.startsWith('/v1/devices/') ? 'DELETE' : 'POST',
  headers: { 'x-shici-protocol': String(PROTOCOL), authorization: 'Bearer ' + token,
    'x-private-marker': 'synthetic-header-marker', 'content-type': 'application/json' },
  body: JSON.stringify({ private: 'synthetic-payload-marker' }),
});

test('unknown failures preserve the contract and expose only the same safe category as the correlated log', async () => {
  const cases = [
    ['no such column: private_column', 'schema_error'],
    ['UNIQUE constraint failed: private_table.private_column', 'constraint_error'],
    ['SQLITE_FULL: database or disk is full', 'storage_full'],
    ['D1_ERROR: Exceeded maximum DB size.', 'storage_full'],
    ['You have reached your storage limit, which prevents you from inserting more data into your database.', 'storage_full'],
    ["Your account has exceeded D1's maximum account storage limit", 'storage_full'],
    ['D1_ERROR: daily row write quota exceeded', 'quota_or_limit'],
    ['Opaque synthetic exception', 'unknown'],
  ];
  const ids = new Set();
  for (const [message, category] of cases) {
    const path = category === 'unknown' ? '/v1/devices/synthetic-device-marker' : '/v1/events';
    const { result: response, lines } = await capture(() => worker.fetch(request(path), {
      DB: { prepare() { throw new Error(message + ' ' + secret + ' Bearer ' + token); } },
    }));
    const body = await response.json();
    assert.equal(response.status, 500);
    assert.equal(body.protocol, PROTOCOL);
    assert.equal(body.error, 'service_error');
    assert.equal(body.failure_category, category);
    assert.deepEqual(Object.keys(body).sort(), ['capabilities', 'error', 'failure_category', 'protocol', 'request_id']);
    assert.equal(lines.length, 1);
    assert.equal(lines[0].length, 1);
    assert.equal(typeof lines[0][0], 'string');
    const entry = JSON.parse(lines[0][0]);
    assert.deepEqual(Object.keys(entry).sort(), ['category', 'request_id', 'route']);
    assert.equal(entry.route, category === 'unknown' ? 'devices.revoke' : 'events.append');
    assert.equal(entry.category, category);
    assert.equal(body.failure_category, entry.category);
    assert.match(entry.request_id, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    assert.equal(body.request_id, entry.request_id);
    ids.add(entry.request_id);
    const emitted = JSON.stringify([entry, body]);
    for (const forbidden of [message, secret, token, 'private_column', 'synthetic-device-marker',
      'synthetic-url-marker', 'synthetic-header-marker', 'synthetic-payload-marker', 'https://']) {
      assert.ok(!emitted.includes(forbidden));
    }
  }
  assert.equal(ids.size, cases.length);
});

test('a known immutable event conflict remains 409 and is not logged as an unknown failure', async () => {
  const db = {
    prepare() {
      return { bind() { return this; }, async first() {
        return { device_id: 'fixture-device', workspace_id: 'fixture-space', name: 'Fixture' };
      } };
    },
    async batch() { throw new Error('event_id_conflict ' + secret); },
  };
  const input = new Request('https://isolated.test/v1/events', { method: 'POST',
    headers: { 'x-shici-protocol': String(PROTOCOL), authorization: 'Bearer ' + token, 'content-type': 'application/json' },
    body: JSON.stringify({ events: [{ event_id: 'fixture-event', device_id: 'fixture-device', device_seq: 1,
      generation_id: 'initial', type: 'answer', occurred_at: '2026-11-20T00:00:00.000Z',
      learning_day: '2026-11-20', payload: { fixture: true } }] }),
  });
  const { result: response, lines } = await capture(() => worker.fetch(input, { DB: db }));
  const body = await response.json();
  assert.equal(response.status, 409);
  assert.equal(body.protocol, PROTOCOL);
  assert.equal(body.error, 'event_conflict');
  assert.equal(body.request_id, undefined);
  assert.equal(body.failure_category, undefined);
  assert.equal(lines.length, 0);
});

test('a successful request produces no additional diagnostic log', async () => {
  const db = { prepare() { return { async first() { return { ok: 1 }; } }; } };
  const { result: response, lines } = await capture(() => worker.fetch(new Request('https://isolated.test/health'), { DB: db }));
  const body = await response.json();
  assert.equal(response.status, 200);
  assert.equal(body.protocol, PROTOCOL);
  assert.equal(body.ok, true);
  assert.equal(body.request_id, undefined);
  assert.equal(body.failure_category, undefined);
  assert.equal(lines.length, 0);
});
