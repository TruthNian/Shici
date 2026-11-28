// Actual Worker + disposable SQLite. These tests never contact a cloud service.
import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { applyTestMigrations } from './apply_test_migrations.mjs';
import { createHash } from 'node:crypto';
import worker, { PROTOCOL, canonical } from '../worker.js';

const hash = value => createHash('sha256').update(value).digest('hex');
class D1 {
  constructor(t) {
    this.db = new DatabaseSync(':memory:');
    t.after(() => this.db.close());
    applyTestMigrations(this.db);
    this.selectedPointPayloads = [];
  }
  prepare(sql) {
    const owner = this, statement = this.db.prepare(sql);
    let values = [];
    return {
      bind(...args) { values = args; return this; },
      async first() {
        const row = statement.get(...values) || null;
        if (sql.includes('SELECT manifest_json,generation_id,workspace_id,point_id,source_event_seq FROM restore_points') && owner.pointReadBarrier) {
          await owner.pointReadBarrier();
        }
        return row;
      },
      async all() {
        const results = statement.all(...values);
        if (sql.includes('manifest_json') && sql.includes('json_each')) {
          owner.selectedPointPayloads.push(results.length);
        }
        return { results };
      },
      async run() { return this._run(); },
      _run() {
        if (statement.columns().length) return { results: statement.all(...values), meta: { changes: 0 } };
        return { meta: { changes: Number(statement.run(...values).changes) } };
      },
    };
  }
  async batch(statements) {
    this.db.exec('BEGIN');
    try {
      const results = statements.map(statement => statement._run());
      this.db.exec('COMMIT');
      return results;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }
}

function fixture(t) {
  const d1 = new D1(t), tokens = { phone: '1'.repeat(64), windows: '2'.repeat(64), other: '3'.repeat(64) };
  for (const id of ['space', 'other-space']) {
    d1.db.prepare('INSERT INTO workspaces VALUES(?,?,1,?,?)').run(id, 'initial', '{}', '2026-11-20T00:00:00.000Z');
  }
  for (const [id, token] of Object.entries(tokens)) {
    d1.db.prepare('INSERT INTO devices(device_id,workspace_id,name,token_sha256,created_at) VALUES(?,?,?,?,?)')
      .run(id, id === 'other' ? 'other-space' : 'space', id, hash(token), '2026-11-20T00:00:00.000Z');
  }
  const api = async (path, { method = 'GET', body, token = tokens.phone } = {}) => {
    const response = await worker.fetch(new Request('https://isolated.test' + path, {
      method,
      headers: { 'x-shici-protocol': String(PROTOCOL), 'content-type': 'application/json',
        'cf-connecting-ip': '127.0.0.1', ...(token ? { authorization: 'Bearer ' + token } : {}) },
      ...(body ? { body: JSON.stringify(body) } : {}),
    }), { DB: d1 });
    return { status: response.status, body: await response.json() };
  };
  const source = (pointId, manifest) => {
    const deviceSeq=100000+(++restoreSources);
    const {reason='manual',created_at='2026-11-20T00:00:00.000Z',...data}=manifest;
    const point={id:pointId,generation_id:'initial',reason,created_at,manifest:data};
    const record=event('restore-source-'+deviceSeq,'restore_point',{point},'phone',deviceSeq);
    d1.db.prepare(`INSERT INTO events(workspace_id,event_id,device_id,device_seq,generation_id,type,occurred_at,
       learning_day,payload_json,received_at,event_sha256,payload_codec,payload_bytes)
       VALUES('space',?,?,?,?,?,?,?,?,?,?,'json',?)`)
      .run(record.event_id,record.device_id,record.device_seq,record.generation_id,record.type,record.occurred_at,
        record.learning_day,canonical(record.payload),record.occurred_at,hash(canonical(record)),Buffer.byteLength(canonical(record.payload)));
    return {point_id:pointId,generation_id:point.generation_id,source_event_id:record.event_id};
  };
  const publish=(body,token)=>api('/v1/restore-points/ref',{method:'POST',body,token});
  let restoreSources=0;
  return { d1, tokens, api, source, publish };
}
const event = (id, type, payload, device = 'phone', sequence = 1) => ({
  event_id: id, device_id: device, device_seq: sequence, generation_id: 'initial', type,
  occurred_at: '2026-11-20T00:00:00.000Z', learning_day: '2026-11-20', payload,
});
async function pairing(api, token) {
  const result = await api('/v1/pair', { method: 'POST', body: {}, token });
  assert.equal(result.status, 201);
  return result.body;
}
const claimBody = (code, suffix = 'one') => ({ code, device_id: 'phone', name: 'Recovered phone',
  claim_id: 'claim-' + suffix, device_token: (suffix === 'two' ? 'b' : 'a').repeat(64) });
const claim = (api, body) => api('/v1/pair/claim', { method: 'POST', token: null, body });

// Mirrors TaskEntry.toJson and the current restore manifest fields. The normal
// UI permits 1,000 tasks. Generated-length IDs + short session drafts require
// more than 128 KiB, but fit the deliberate 512 KiB recovery-only allowance.
function fullDailyManifest() {
  const generation = 'generation-1795132800000000-0123456789abcdef';
  const tasks = Array.from({ length: 1000 }, (_, i) => {
    const sense = 'w-standard-reference-' + i.toString().padStart(4, '0') + '-sense';
    return { id: generation + '|2026-11-20|' + sense, generation_id: generation,
      learning_day: '2026-11-20', sense_id: sense, word_id: 'w-standard-reference-' + i.toString().padStart(4, '0'),
      kind: 'new', started: false, completed: false };
  });
  return { generation_id: generation, format_version: 2, event_count: 1000,
    event_ranges: [{ device_id: 'phone', from_seq: 1, to_seq: 1000 }], extra_event_ids: [],
    active_event_ranges: [{ device_id: 'phone', from_seq: 1, to_seq: 1000 }], extra_included_event_ids: [],
    learning_timezone: 'Asia/Singapore', day_start_hour: 4, learning_day_config_version: 1,
    new_limit: 1000, review_limit: 0, group_size: 5, content_version: '64-test', content_versions: ['64-test'],
    session_event_ids: ['session-head'], session_drafts: { 'session-current': { draft: '未提交', meaning_draft: '',
      listening_protocol_version: 2, listening_responses: {} } }, active_session_id: 'session-current',
    tasks, session: null, content_sha256: 'f'.repeat(64), media_cloud_backup: false };
}

test('v58 normal 1000-task recovery records and immutable retries fit the bounded allowance', async t => {
  const { api } = fixture(t), manifest = fullDailyManifest();
  const bytes = Buffer.byteLength(canonical(manifest));
  assert.ok(bytes > 128 * 1024 && bytes < 512 * 1024, String(bytes));
  t.diagnostic('1,000 generated-length task IDs + recovery fields: ' + bytes + ' UTF-8 bytes');
  const point = { id: 'point-1000', reason: 'before_reset', generation_id: manifest.generation_id,
    created_at: '2026-11-20T00:00:00.000Z', event_count: 1000, manifest };
  const original = event('already-created-point', 'restore_point', { point, learning_day_config_version: 1 });
  for (const record of [original, event('restored-1000', 'generation_restored', {
    previous_generation_id: 'initial', included_event_ranges: manifest.active_event_ranges,
    extra_included_event_ids: [], tasks: manifest.tasks, session: null, content_version: '64-test',
  }, 'phone', 2)]) {
    const result = await api('/v1/events', { method: 'POST', body: { events: [record] } });
    assert.equal(result.status, 200);
    const retry = await api('/v1/events', { method: 'POST', body: { events: [record] } });
    assert.equal(retry.status, 200); assert.equal(retry.body.inserted, 0);
  }
  const pointResult = await api('/v1/restore-points/ref', { method: 'POST', body: {
    point_id: point.id, generation_id: point.generation_id, source_event_id: original.event_id,
  } });
  assert.equal(pointResult.status, 201);
  const page = await api('/v1/events?limit=500');
  const { seq, ...downloaded } = page.body.events[0];
  assert.deepEqual(downloaded, original); assert.ok(seq > 0);
  assert.equal(page.body.capabilities.recovery_payload_bytes, 512 * 1024);
});

test('v58 a single valid recovery original can be imported without widening ordinary or mixed carriers', async t => {
  const { api, source, publish } = fixture(t), manifest = fullDailyManifest();
  const original = event('offline-point', 'restore_point', { point: { id: 'p', manifest } }, 'offline', 7);
  const carrier = event('single-recovery', 'history_imported', { format: 1, events: [original] });
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [carrier] } })).status, 200);
  const page = await api('/v1/events');
  assert.deepEqual(page.body.events[0].payload.events[0], original);
  const ordinary = event('ordinary-large', 'answer', { tasks: manifest.tasks }, 'phone', 2);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [ordinary] } })).status, 413);
  const mixed = event('mixed-recovery', 'history_imported', { format: 1,
    events: [original, event('second-original', 'answer', {}, 'offline', 8)] }, 'phone', 3);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [mixed] } })).status, 413);
  const tooLarge = event('oversized-recovery', 'generation_restored', { data: 'x'.repeat(512 * 1024) }, 'phone', 4);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [tooLarge] } })).status, 413);
  const hugeRequest = event('huge-body', 'restore_point', { data: 'x'.repeat(1024 * 1024) }, 'phone', 5);
  const huge = await api('/v1/events', { method: 'POST', body: { events: [hugeRequest] } });
  assert.equal(huge.status, 413); assert.equal(huge.body.error, 'body_too_large');
  const bad = event('invalid-original', 'history_imported', { format: 1, events: [{ ...original, device_seq: 0 }] }, 'phone', 6);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [bad] } })).status, 400);
  const oversizedManifest = await publish(source('oversized-manifest', {data:'x'.repeat(512*1024)}));
  assert.equal(oversizedManifest.status, 413); assert.equal(oversizedManifest.body.error, 'manifest_too_large');
});

test('v58 exact recovery payload and manifest boundaries leave room for immutable wire wrappers', async t => {
  const { api, source, publish } = fixture(t);
  const paddedPayload = bytes => ({ data: 'x'.repeat(bytes - Buffer.byteLength(canonical({ data: '' }))) });
  const original = event('payload-at-512k', 'content_revision', paddedPayload(512 * 1024));
  assert.equal(Buffer.byteLength(canonical(original.payload)), 512 * 1024);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [original] } })).status, 200);
  const imported = event('carrier-at-512k-plus-header', 'history_imported', { format: 1, events: [original] }, 'phone', 2);
  const carrierBytes = Buffer.byteLength(canonical(imported.payload));
  assert.ok(carrierBytes > 512 * 1024 && carrierBytes < 576 * 1024);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [imported] } })).status, 200);
  const invalidSource = { ...original, event_id: 'oversized-original', device_seq: 3,
    payload: paddedPayload(512 * 1024 + 1) };
  const invalidCarrier = event('oversized-original-carrier', 'history_imported', { format: 1, events: [invalidSource] }, 'phone', 4);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [invalidCarrier] } })).status, 413);

  const metadata = { reason:'before_remote_restore', created_at:'2026-11-20T00:00:00.000001Z' };
  const metadataOverhead = Buffer.byteLength(canonical({data:'',...metadata}))-Buffer.byteLength(canonical({data:''}));
  const manifest = paddedPayload(500 * 1024 - metadataOverhead);
  // Exact RestorePoint.toJson shape, max valid ID lengths, the longest emitted
  // reason, microsecond UTC time and safe-integer metadata all fit well inside
  // the reserved 12 KiB, without shrinking or rewriting the manifest itself.
  const point = { id: 'p'.repeat(128), reason: 'before_remote_restore', generation_id: 'g'.repeat(128),
    created_at: '2026-11-20T00:00:00.000001Z', event_count: Number.MAX_SAFE_INTEGER, manifest };
  const pointEvent = event('manifest-at-500k', 'restore_point', { point,
    learning_day_config_version: Number.MAX_SAFE_INTEGER }, 'phone', 5);
  const wrapperBytes = Buffer.byteLength(canonical(pointEvent.payload)) - Buffer.byteLength(canonical(manifest));
  assert.ok(wrapperBytes < 12 * 1024); t.diagnostic('Maximum tested RestorePoint wrapper: ' + wrapperBytes + ' bytes');
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [pointEvent] } })).status, 200);
  const stored = await publish({
    point_id: point.id, generation_id: point.generation_id, source_event_id: pointEvent.event_id,
  });
  assert.equal(stored.status, 201);
  assert.equal(stored.body.capabilities.history_single_payload_bytes, 576 * 1024);
  assert.equal(stored.body.capabilities.restore_manifest_bytes, 500 * 1024);
  assert.equal((await publish(source('manifest-over-500k', {
    ...paddedPayload(500 * 1024 - metadataOverhead + 1), ...metadata,
  }))).status, 413);
});

test('v58 authenticated device state recovers the maximum live or imported origin sequence in its own workspace', async t => {
  const { api, d1, tokens } = fixture(t);
  assert.equal((await api('/v1/device-state', { token: null })).status, 401);
  const empty = await api('/v1/device-state');
  assert.equal(empty.status, 200); assert.equal(empty.body.device_id, 'phone'); assert.equal(empty.body.device_seq, 0);
  assert.equal(empty.body.workspace.workspace_id, 'space');
  assert.equal(empty.body.capabilities.device_sequence_recovery, true);
  assert.equal((await api('/v1/events', { method: 'POST', body: {
    events: [event('own-live', 'answer', {}, 'phone', 10)],
  } })).status, 200);
  const original = event('own-imported', 'answer', {}, 'phone', 25);
  assert.equal((await api('/v1/events', { method: 'POST', token: tokens.windows, body: {
    events: [event('peer-carrier', 'history_imported', { format: 1, events: [original] }, 'windows', 900)],
  } })).status, 200);
  assert.equal((await api('/v1/events', { method: 'POST', token: tokens.other, body: {
    events: [event('other-space-carrier', 'history_imported', { format: 1,
      events: [event('unrelated-import', 'answer', {}, 'phone', 800)] }, 'other', 700)],
  } })).status, 200);
  const before = d1.db.prepare('SELECT COUNT(*) n FROM events').get().n;
  const recovered = await api('/v1/device-state?device_id=windows');
  assert.equal(recovered.status, 200); assert.equal(recovered.body.device_id, 'phone'); assert.equal(recovered.body.device_seq, 25);
  assert.equal((await api('/v1/device-state', { token: tokens.windows })).body.device_seq, 900);
  assert.equal((await api('/v1/device-state', { token: tokens.other })).body.device_seq, 700);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM events').get().n, before);
  assert.equal((await api('/v1/devices/phone', { method: 'DELETE', token: tokens.windows })).status, 200);
  assert.equal((await api('/v1/device-state')).status, 401);
});

test('v58 lost claim replies recover after expiry, and identical concurrent claims share the same credential', async t => {
  const { api, d1, tokens } = fixture(t), grant = await pairing(api, tokens.windows), body = claimBody(grant.code);
  const first = await claim(api, body); // Treat this successfully committed reply as lost.
  assert.equal(first.status, 201); assert.equal(first.body.token, body.device_token);
  d1.db.prepare('UPDATE pairings SET expires_at=0 WHERE pairing_id=?').run(grant.pairing_id);
  const recovered = await claim(api, body);
  assert.equal(recovered.status, 201); assert.equal(recovered.body.token, first.body.token);
  assert.equal((await api('/v1/workspace', { token: tokens.phone })).status, 401);
  assert.equal((await api('/v1/workspace', { token: recovered.body.token })).status, 200);
  const another = await pairing(api, tokens.windows), next = claimBody(another.code, 'two');
  const concurrent = await Promise.all([claim(api, next), claim(api, next)]);
  assert.deepEqual(concurrent.map(row => row.status), [201, 201]);
  assert.ok(concurrent.every(row => row.body.token === next.device_token));
});

test('v58 completed claims cannot revive a revoked token or overwrite a later re-pair', async t => {
  const { api, tokens } = fixture(t), grant = await pairing(api, tokens.windows), body = claimBody(grant.code);
  assert.equal((await claim(api, body)).status, 201);
  assert.equal((await api('/v1/devices/phone', { method: 'DELETE', token: tokens.windows })).status, 200);
  assert.equal((await claim(api, body)).status, 409);
  assert.equal((await api('/v1/workspace', { token: body.device_token })).status, 401);
  const nextGrant = await pairing(api, tokens.windows), next = claimBody(nextGrant.code, 'two');
  assert.equal((await claim(api, next)).status, 201);
  assert.equal((await claim(api, body)).status, 409);
  assert.equal((await api('/v1/workspace', { token: next.device_token })).status, 200);
  assert.equal((await api('/v1/workspace', { token: body.device_token })).status, 401);
});

test('v58 incomplete claim proofs are rejected without consuming the grant', async t => {
  const { api, tokens } = fixture(t), grant = await pairing(api, tokens.windows), body = claimBody(grant.code);
  for (const invalid of [{ ...body, device_token: undefined }, { ...body, claim_id: undefined },
    { ...body, device_token: 'short' }, { ...body, device_id: undefined }]) {
    assert.equal((await claim(api, invalid)).status, 400);
  }
  assert.equal((await claim(api, body)).status, 201);
  assert.equal((await claim(api, { ...body, claim_id: 'different-claim' })).status, 409);
});

test('v58 concurrent restore point conflicts are atomic, while identical retries stay idempotent', async t => {
  const { d1, tokens, source, publish } = fixture(t);
  const first=source('same-point',{snapshot:'first'});
  const second=source('same-point',{snapshot:'second'});
  const responses=await Promise.all([publish(first),publish(second)]);
  assert.deepEqual(responses.map(row=>row.status).sort(),[201,409]);
  const winner=responses[0].status===201?first:second;
  assert.equal((await publish(winner)).status,201);
  assert.equal((await publish(winner,tokens.other)).status,409);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM restore_points').get().n,1);
});

test('v58 a matching historical restore manifest becomes a reference without changing its contents', async t => {
  const {api,d1,source,publish}=fixture(t);
  const createdAt='2026-11-20T00:00:00.000Z';
  const manifest={tasks:[],reason:'manual',created_at:createdAt};
  d1.db.prepare('INSERT INTO restore_points(point_id,workspace_id,created_by,generation_id,manifest_json,created_at) VALUES(?,?,?,?,?,?)')
    .run('legacy-point','space','phone','initial',JSON.stringify(manifest),createdAt);
  const before=(await api('/v1/restore-points')).body.points;
  const reference=source('legacy-point',manifest);
  assert.equal((await publish(reference)).status,201);
  assert.equal((await publish(reference)).status,201);
  assert.ok(d1.db.prepare('SELECT source_event_seq FROM restore_points').get().source_event_seq>0);
  assert.deepEqual((await api('/v1/restore-points')).body.points,before);
});

function seedPoints(d1, count, manifest = { reason: 'important' }) {
  const insert = d1.db.prepare('INSERT INTO restore_points(point_id,workspace_id,created_by,generation_id,manifest_json,created_at) VALUES(?,?,?,?,?,?)');
  for (let i = 0; i < count; i++) {
    insert.run('kept-' + i.toString().padStart(4, '0'), 'space', 'phone', 'initial', canonical(manifest),
      new Date(Date.UTC(2026, 0, 1, Math.floor(i / 3))).toISOString());
  }
}

test('v58 stable restore point pages reach old important points beyond the former 200-row cap', async t => {
  const { api, d1 } = fixture(t); seedPoints(d1, 243);
  const legacyDefault = await api('/v1/restore-points');
  assert.equal(legacyDefault.body.points.length, 200);
  const expected = d1.db.prepare('SELECT point_id FROM restore_points ORDER BY created_at DESC,point_id DESC').all().map(row => row.point_id);
  const actual = []; let cursor = null;
  for (let page = 0; page < 5; page++) {
    const result = await api('/v1/restore-points?limit=75' + (cursor ? '&after=' + encodeURIComponent(cursor) : ''));
    assert.equal(result.status, 200); assert.equal(typeof result.body.has_more, 'boolean');
    actual.push(...result.body.points.map(row => row.point_id));
    if (!result.body.has_more) { assert.equal(result.body.next_cursor, null); break; }
    assert.equal(typeof result.body.next_cursor, 'string'); assert.notEqual(result.body.next_cursor, cursor);
    cursor = result.body.next_cursor;
  }
  assert.deepEqual(actual, expected); assert.equal(new Set(actual).size, 243);
});

test('v58 restore point pages bound payload bytes before fetching large manifests', async t => {
  const { api, d1 } = fixture(t), manifest = fullDailyManifest(); seedPoints(d1, 5, manifest);
  const received = []; let cursor = null;
  for (let page = 0; page < 6; page++) {
    const result = await api('/v1/restore-points?limit=200' + (cursor ? '&after=' + encodeURIComponent(cursor) : ''));
    assert.equal(result.status, 200); assert.ok(Buffer.byteLength(JSON.stringify(result.body.points)) <= 700000);
    received.push(...result.body.points.map(row => row.point_id));
    if (!result.body.has_more) break;
    cursor = result.body.next_cursor; assert.equal(typeof cursor, 'string');
  }
  assert.equal(new Set(received).size, 5);
  assert.ok(d1.selectedPointPayloads.length > 1); assert.ok(d1.selectedPointPayloads.every(n => n <= 2));
});

test('v58 restore point page parameters reject malformed limits and cursors', async t => {
  const { api } = fixture(t);
  for (const query of ['limit=0', 'limit=201', 'limit=-1', 'limit=word', 'after=bad-cursor',
    'after=' + Buffer.from(JSON.stringify(['2026-01-01', 'bad id'])).toString('base64url')]) {
    assert.equal((await api('/v1/restore-points?' + query)).status, 400, query);
  }
});

test('v58 encoded legal IDs remain manageable, and malformed paths still fail validation', async t => {
  const { api, d1, tokens, source, publish } = fixture(t);
  const deviceId = 'phone:legal', deviceToken = 'd'.repeat(64);
  d1.db.prepare('INSERT INTO devices(device_id,workspace_id,name,token_sha256,created_at) VALUES(?,?,?,?,?)')
    .run(deviceId, 'space', deviceId, hash(deviceToken), '2026-11-20T00:00:00.000Z');
  assert.equal((await api('/v1/devices/' + encodeURIComponent(deviceId), { method: 'DELETE', token: tokens.windows })).status, 200);
  assert.equal((await api('/v1/workspace', { token: deviceToken })).status, 401);
  const pointId = 'point:legal';
  assert.equal((await publish(source(pointId,{reason:'manual'}))).status,201);
  assert.equal((await api('/v1/restore-points/' + encodeURIComponent(pointId), { method: 'DELETE' })).status, 200);
  assert.equal(d1.db.prepare('SELECT removed FROM restore_points WHERE point_id=?').get(pointId).removed, 1);
  for (const path of ['/v1/devices/bad%escape', '/v1/restore-points/bad%escape',
    '/v1/devices/bad%2Fid', '/v1/restore-points/bad%2Fid']) {
    assert.equal((await api(path, { method: 'DELETE' })).status, 400, path);
  }
});
