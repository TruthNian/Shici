// Real SQLite + the production Worker. All requests remain inside this process.
import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { applyTestMigrations } from './apply_test_migrations.mjs';
import { createHash } from 'node:crypto';
import worker, { PROTOCOL } from '../worker.js';

class D1 {
  constructor() {
    this.db = new DatabaseSync(':memory:');
    applyTestMigrations(this.db);
  }
  prepare(sql) {
    const owner = this, statement = this.db.prepare(sql);
    let values = [];
    return {
      bind(...args) { values = args; return this; },
      async first() { return statement.get(...values) || null; },
      isHistory: sql.includes('AS last_candidate'),
      async all() { return {results:statement.all(...values)}; },
      async run() { return this._run(); },
      _run() {
        if (statement.columns().length) return { results: statement.all(...values), meta: { changes: 0 } };
        return { meta: { changes: Number(statement.run(...values).changes) } };
      },
    };
  }
  async batch(statements) {
    const reading = statements.some(statement => statement.isHistory);
    if (reading) {
      const before = this.beforeMetadata;
      this.beforeMetadata = null;
      if (before) await before();
    }
    this.db.exec('BEGIN');
    let result;
    try {
      result = statements.map(statement => statement._run());
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
    if (reading) {
      const after = this.afterMetadata;
      this.afterMetadata = null;
      if (after) await after();
    }
    return result;
  }
}

function event(id, sequence, generation = 'initial') {
  return {
    event_id: id, device_id: 'source-device', device_seq: sequence,
    generation_id: generation, type: 'answer',
    occurred_at: '2026-11-10T00:00:00.000Z', learning_day: '2026-11-10',
    payload: { synthetic: true },
  };
}

function fixture(t) {
  const d1 = new D1();
  t.after(() => d1.db.close());
  const token = 'a'.repeat(64);
  d1.db.prepare('INSERT INTO workspaces VALUES(?,?,1,?,?)')
    .run('synthetic-space', 'initial', '{}', '2026-11-10T00:00:00.000Z');
  d1.db.prepare('INSERT INTO devices(device_id,workspace_id,name,token_sha256,created_at) VALUES(?,?,?,?,?)')
    .run('source-device', 'synthetic-space', 'synthetic source',
      createHash('sha256').update(token).digest('hex'), '2026-11-10T00:00:00.000Z');
  const api = async (path, method = 'GET', body) => {
    const response = await worker.fetch(new Request('https://isolated.test' + path, {
      method,
      headers: { authorization: 'Bearer ' + token, 'x-shici-protocol': String(PROTOCOL), 'content-type': 'application/json' },
      ...(body ? { body: JSON.stringify(body) } : {}),
    }), { DB: d1 });
    assert.ok(response.ok, `isolated Worker returned ${response.status}`);
    return response.json();
  };
  const publish = async () => {
    await api('/v1/events', 'POST', { events: [event('restored-answer', 2, 'restored')] });
    await api('/v1/workspace', 'PUT', { generation_id: 'restored', expected_revision: 1 });
  };
  return { d1, api, publish };
}

test('a final page cannot advertise a restore published after its event boundary', async t => {
  const { d1, api, publish } = fixture(t);
  await api('/v1/events', 'POST', { events: [event('original-answer', 1)] });
  d1.afterMetadata = publish;
  const page = await api('/v1/events?after=0&limit=500');
  assert.equal(page.has_more, false);
  assert.deepEqual(page.events.map(event => event.event_id), ['original-answer']);
  assert.equal(page.workspace.generation_id, 'initial',
    'a pairing must not finish a newer generation whose events were outside this page');
  assert.equal(page.workspace.revision, 1);

  const next = await api('/v1/events?after=' + page.cursor + '&limit=500');
  assert.deepEqual(next.events.map(event => event.event_id), ['restored-answer']);
  assert.equal(next.workspace.generation_id, 'restored');
  assert.equal(next.workspace.revision, 2);
  assert.ok(next.cursor > page.cursor);
  const tail = await api('/v1/events?after=' + next.cursor + '&limit=500');
  assert.deepEqual(tail.events, []);
  assert.equal(tail.cursor, next.cursor);
  assert.equal(tail.workspace.revision, 2);
});

test('publication before event selection preserves every event for subsequent pages', async t => {
  const { d1, api, publish } = fixture(t);
  await api('/v1/events', 'POST', { events: [event('original-answer', 1)] });
  d1.beforeMetadata = publish;
  const first = await api('/v1/events?after=0&limit=1');
  assert.deepEqual(first.events.map(event => event.event_id), ['original-answer']);
  assert.equal(first.has_more, true);
  const last = await api('/v1/events?after=' + first.cursor + '&limit=1');
  assert.deepEqual(last.events.map(event => event.event_id), ['restored-answer']);
  assert.equal(last.has_more, false);
  assert.equal(last.workspace.generation_id, 'restored');
  assert.equal(last.workspace.revision, 2);
  assert.ok(last.cursor > first.cursor);
});
