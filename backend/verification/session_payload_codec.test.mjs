// Actual Worker and disposable SQLite only. No cloud calls or real learning data.
import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { applyTestMigrations } from './apply_test_migrations.mjs';
import { createHash, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { gzipSync, gunzipSync } from 'node:zlib';
import worker, { PROTOCOL, canonical } from '../worker.js';
import { FRAME_CODEC, FRAME_HASH_DOMAIN, splitSessionFrame } from '../session_frame.mjs';

const stamp = '2026-11-20T00:00:00.000Z';
const hash = value => createHash('sha256').update(value).digest('hex');
const storedGzip = text => JSON.stringify(gzipSync(Buffer.from(text)).toString('base64'));
const event = (id, sequence = 1, payload = { session: { draft: '教学与练习。'.repeat(500) } },
  device = 'phone', type = 'session_saved') => ({
  event_id: id, device_id: device, device_seq: sequence, generation_id: 'initial', type,
  occurred_at: stamp, learning_day: '2026-11-20', payload,
});

class D1 {
  constructor(t) {
    this.db = new DatabaseSync(':memory:');
    t.after(() => this.db.close());
    applyTestMigrations(this.db);
    this.reportedSize = undefined;
    this.beforeRun = null;
    this.afterFirst = null;
    this.afterAll = null;
    this.queries = [];
    this.roundTrips = 0;
  }
  prepare(sql) {
    const owner = this, statement = this.db.prepare(sql);
    let values = [];
    return {
      bind(...args) { values = args; return this; },
      async first() {
        owner.roundTrips++;
        owner.queries.push(sql);
        const result = statement.get(...values) || null;
        if (owner.afterFirst) await owner.afterFirst(sql, values, result);
        return result;
      },
      async all() {
        owner.roundTrips++;
        owner.queries.push(sql);
        const result = {results: statement.all(...values), meta: owner.meta()};
        if (owner.afterAll) await owner.afterAll(sql, values);
        return result;
      },
      async run() { return this._run(); },
      _run() {
        owner.queries.push(sql);
        if (owner.beforeRun) owner.beforeRun(sql, values);
        if (statement.columns().length) return { results: statement.all(...values), meta: owner.meta() };
        return { results: [], meta: owner.meta({ changes: Number(statement.run(...values).changes) }) };
      },
    };
  }
  meta(extra = {}) {
    return { ...extra, ...(this.reportedSize === undefined ? {} : { size_after: this.reportedSize }) };
  }
  async batch(statements) {
    this.roundTrips++;
    this.db.exec('BEGIN');
    try {
      const result = statements.map(statement => statement._run());
      this.db.exec('COMMIT');
      return result;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }
}

function fixture(t) {
  const d1 = new D1(t), tokens = { phone: '1'.repeat(64), windows: '2'.repeat(64), other: '3'.repeat(64) };
  for (const space of ['space', 'other-space']) {
    d1.db.prepare('INSERT INTO workspaces VALUES(?,?,1,?,?)').run(space, 'initial', '{}', stamp);
  }
  for (const [device, token] of Object.entries(tokens)) {
    d1.db.prepare('INSERT INTO devices(device_id,workspace_id,name,token_sha256,created_at) VALUES(?,?,?,?,?)')
      .run(device, device === 'other' ? 'other-space' : 'space', device, hash(token), stamp);
  }
  const api = async (path, {
    method = 'GET', body, token = tokens.phone, componentWrites='enabled',
    anchorWrites, fastRead, archives, compactSessions, sessionEncoding, protocol=PROTOCOL, rawWire=false,
  } = {}) => {
    if (path==='/v1/events' && method==='POST' && !rawWire && body?.events) {
      const parts=new Map(body.parts);
      const events=await Promise.all(body.events.map(async record => {
        if (record.type!=='session_saved' || Array.isArray(record.payload)) return record;
        const payload=await splitSessionFrame(record.payload,value=>{
          const text=canonical(value),id=hash(FRAME_HASH_DOMAIN+text);
          parts.set(id,text);
          return id;
        });
        return {...record,payload};
      }));
      body={...body,events,parts:[...parts]};
    }
    const response = await worker.fetch(new Request('https://isolated.test' + path, {
      method, headers: { 'x-shici-protocol': String(protocol), 'content-type': 'application/json',
        ...(token ? { authorization: 'Bearer ' + token } : {}),
        ...(sessionEncoding ? { 'x-shici-session-encoding': sessionEncoding } : {}) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    }), { DB:d1, SESSION_COMPONENT_WRITES:componentWrites, SESSION_ANCHOR_WRITES:anchorWrites, SYNC_FAST_READ:fastRead, COMPACT_SESSION_RECORDS:compactSessions, ...archives });
    const text = await response.text();
    return {status:response.status,body:JSON.parse(text),text};
  };
  const seed = (record, { codec = 'json', fingerprint = hash(canonical(record)), bytes } = {}) => {
    const raw = canonical(record.payload);
    const payload = codec === 'gzip-base64' ? storedGzip(raw) : raw;
    d1.db.prepare(`INSERT INTO events(workspace_id,event_id,device_id,device_seq,generation_id,type,occurred_at,
      learning_day,payload_json,received_at,event_sha256,payload_codec,payload_bytes) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)`)
      .run(record.device_id === 'other' ? 'other-space' : 'space', record.event_id, record.device_id,
        record.device_seq, record.generation_id, record.type, record.occurred_at, record.learning_day,
        payload, stamp, fingerprint, codec, bytes === undefined ? Buffer.byteLength(raw) : bytes);
  };
  const stored = id => d1.db.prepare('SELECT * FROM events WHERE event_id=?').get(id);
  const compact = (id, options = {}) => api('/v1/maintenance/compact-session', {
    method: 'POST', body: { event_id: id }, ...options,
  });
  const deduplicate = (id, options = {}) => api('/v1/maintenance/deduplicate-session', {
    method: 'POST', body: { event_id: id }, ...options,
  });
  const seedDag = async record => {
    seed(record);
    const result=await deduplicate(record.event_id);
    assert.equal(result.status,200,JSON.stringify(result.body));
    assert.equal(stored(record.event_id).payload_codec,'json-dag-v1');
  };
  return { d1, tokens, api, seed, stored, compact, deduplicate, seedDag };
}

function originalFromWire(wire) {
  const { seq, ...record } = wire;
  assert.ok(Number.isSafeInteger(seq) && seq > 0);
  assert.deepEqual(Object.keys(record).sort(),
    ['device_id', 'device_seq', 'event_id', 'generation_id', 'learning_day', 'occurred_at', 'payload', 'type']);
  return record;
}
function firstReference(encoded) {
  if(encoded[0]==='r') return encoded[1];
  if(encoded[0]==='v') return undefined;
  const children=encoded[0]==='o'?[encoded[1][0],...encoded[1][1]]:encoded[1];
  for(const child of children) {const id=firstReference(child);if(id) return id;}
  return undefined;
}
function matchingNodes(d1,value) {
  const rows=d1.db.prepare('SELECT node_sha256,node_json FROM session_payload_nodes').all();
  const nodes=new Map(rows.map(row=>[row.node_sha256,JSON.parse(row.node_json)])),cache=new Map();
  function decode([tag,value]) {
    if(tag==='v') return value;
    if(tag==='r') {if(!cache.has(value)) cache.set(value,decode(nodes.get(value)));return cache.get(value);}
    if(tag==='o') return Object.fromEntries(decode(value[0]).map((key,i)=>[key,decode(value[1][i])]));
    const children=value.map(decode);return tag==='c'?children.flat():children;
  }
  const text=canonical(value);
  return rows.filter(row=>canonical(decode(['r',row.node_sha256]))===text);
}

test('mixed plain and gzip rows retain original Unicode wire records and fingerprints', async t => {
  const { api, seed, stored } = fixture(t);
  const plain = event('plain', 1, { answer: '独立完成', unicode: 'café 👩🏽‍🏫',
    escaped: '\"}],\n\\end', nested: { events: [true, null, { text: '"quoted"' }] } }, 'phone', 'answer');
  const compressed = event('compressed', 2);
  seed(plain); seed(compressed, { codec: 'gzip-base64' });
  const result = await api('/v1/events?after=0&limit=500');
  assert.equal(result.status, 200);
  assert.deepEqual(result.body.events.map(originalFromWire), [plain, compressed]);
  assert.equal(result.body.has_more, false);
  assert.equal(result.body.capabilities.session_payload_codec, 'gzip-base64');
  assert.equal(result.body.capabilities.session_compaction, true);
  assert.equal(stored(compressed.event_id).event_sha256, hash(canonical(compressed)));
  assert.equal('storage_bytes' in result.body, false, 'missing D1 metadata must not be fabricated');
});

test('all new sessions in a batch share structural storage and duplicate retries stay immutable', async t => {
  const { api, stored, d1 } = fixture(t);
  const records = [event('batch-a', 1), event('batch-b', 2), event('batch-c', 3)];
  const first = await api('/v1/events', { method: 'POST', body: { events: records } });
  assert.equal(first.status, 200);
  assert.deepEqual(first.body.event_ids, records.map(record => record.event_id));
  assert.equal(d1.db.prepare("SELECT COUNT(*) n FROM events WHERE payload_codec='session-frame-v1'").get().n, 3);
  const nodesBefore = d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all();
  const before = records.map(record => ({ ...stored(record.event_id) }));
  const retry = await api('/v1/events', { method: 'POST', body: { events: records } });
  assert.equal(retry.status, 200);
  assert.deepEqual(records.map(record => ({ ...stored(record.event_id) })), before);
  assert.deepEqual(d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all(),nodesBefore);
  assert.deepEqual((await api('/v1/events?limit=500')).body.events.map(originalFromWire), records);
});

test('a retry leaves its old representation unchanged while new rows use components', async t => {
  const { api, seed, stored } = fixture(t);
  const old = event('old-large', 1), fresh = event('fresh-large', 2);
  seed(old);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [old, fresh] } })).status, 200);
  assert.equal(stored(old.event_id).payload_codec, 'json');
  assert.equal(stored(fresh.event_id).payload_codec, FRAME_CODEC);
});

test('uncompressible input does not bypass structural storage for later snapshots', async t => {
  const { api, stored } = fixture(t);
  const raw = randomBytes(4096).toString('base64');
  const first = event('no-savings', 1, { session: { draft: raw } });
  assert.ok(Buffer.byteLength(storedGzip(canonical(first.payload))) >= Buffer.byteLength(canonical(first.payload)));
  const second = event('not-attempted', 2);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [first, second] } })).status, 200);
  assert.equal(stored(first.event_id).payload_codec, FRAME_CODEC);
  assert.equal(stored(second.event_id).payload_codec, FRAME_CODEC);
  assert.deepEqual((await api('/v1/events?limit=500')).body.events.map(originalFromWire),[first,second]);
});

test('a true conflict later in the upload rolls back its earlier candidate completely', async t => {
  const { api, seed, stored, d1 } = fixture(t);
  const original = event('immutable', 1);
  seed(original, { codec: 'gzip-base64' });
  const newCandidate = event('must-roll-back', 2);
  const conflict = { ...original, payload: { session: { draft: 'different original' } } };
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [newCandidate, conflict] } })).status, 409);
  assert.equal(stored(newCandidate.event_id), undefined);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM events').get().n, 1);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n,0);
  assert.equal(stored(original.event_id).event_sha256, hash(canonical(original)));
});

test('history import matches a gzip live event by its decoded original and rejects a changed original', async t => {
  const { api, seed, d1 } = fixture(t);
  const original = event('remote-original', 1, undefined, 'windows');
  seed(original, { codec: 'gzip-base64' });
  const carrier = event('matching-carrier', 1, { format: 1, events: [original] }, 'phone', 'history_imported');
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [carrier] } })).status, 200);
  const changed = { ...original, payload: { session: { draft: 'changed' } } };
  const bad = event('bad-carrier', 2, { format: 1, events: [changed] }, 'phone', 'history_imported');
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [bad] } })).status, 409);
  assert.equal(d1.db.prepare("SELECT COUNT(*) n FROM events WHERE event_id='bad-carrier'").get().n, 0);
  assert.deepEqual((await api('/v1/events?limit=500')).body.events.map(originalFromWire), [original, carrier]);
});

test('read pagination budgets decoded UTF-8 bytes rather than tiny compressed representations', async t => {
  const { api, seed } = fixture(t);
  const records = Array.from({ length: 8 }, (_, i) =>
    event('page-' + i, i + 1, { session: { draft: '教学'.repeat(17000) } }));
  for (const record of records) seed(record, { codec: 'gzip-base64' });
  const first = await api('/v1/events?after=0&limit=500');
  assert.equal(first.status, 200);
  assert.ok(first.body.events.length > 0 && first.body.events.length < records.length);
  assert.ok(Buffer.byteLength(JSON.stringify(first.body.events)) <= 196608);
  assert.equal(first.body.has_more, true);
  const received=[...first.body.events];let page=first;
  for(let i=0;page.body.has_more;i++) {
    assert.ok(i<records.length,'bounded pages must keep advancing');
    const next=await api('/v1/events?after='+page.body.cursor+'&limit=500');
    assert.equal(next.status,200);assert.ok(next.body.cursor>page.body.cursor);
    assert.ok(Buffer.byteLength(JSON.stringify(next.body.events))<=196608);
    received.push(...next.body.events);page=next;
  }
  assert.deepEqual(received.map(originalFromWire),records);
});

test('invalid stored encoding fails closed without a cursor', async t => {
  for (const variant of ['unknown_codec', 'bad_gzip', 'size_mismatch', 'excessive_declared_size',
    'excessive_expansion', 'invalid_utf8', 'array_payload']) {
    await t.test(variant, async t => {
      const { api, seed, d1 } = fixture(t);
      const record = event('damaged', 1);
      seed(record, { codec: 'gzip-base64' });
      if (variant === 'unknown_codec') {
        d1.db.prepare("UPDATE events SET payload_codec='future-unsupported' WHERE event_id=?").run(record.event_id);
      } else if (variant === 'bad_gzip') {
        d1.db.prepare('UPDATE events SET payload_json=? WHERE event_id=?').run(JSON.stringify('bm90LWd6aXA='), record.event_id);
      } else if (variant === 'excessive_expansion' || variant === 'invalid_utf8' || variant === 'array_payload') {
        const raw = variant === 'excessive_expansion' ? Buffer.from(JSON.stringify({ data: 'a'.repeat(2000000) }))
          : variant === 'invalid_utf8' ? Buffer.from([0x7b,0x22,0x78,0x22,0x3a,0x22,0xff,0x22,0x7d])
            : Buffer.from('[]');
        const payloadBytes = Math.min(raw.length, 589824);
        d1.db.prepare('UPDATE events SET payload_json=?,payload_bytes=? WHERE event_id=?')
          .run(storedGzip(raw), payloadBytes, record.event_id);
      } else {
        const bytes = variant === 'size_mismatch' ? 1 : 1000000000;
        d1.db.prepare('UPDATE events SET payload_bytes=? WHERE event_id=?').run(bytes, record.event_id);
      }
      const result = await api('/v1/events?after=0&limit=500');
      assert.equal(result.status, 500);
      assert.equal(result.body.error, 'service_error');
      assert.equal('cursor' in result.body, false);
      assert.equal('events' in result.body, false);
    });
  }
});

test('authorized one-row compaction is lossless, idempotent, and preserves event coordinates', async t => {
  const { api, seed, stored, compact } = fixture(t);
  const record = event('compact-me', 1);
  seed(record);
  const before = { ...stored(record.event_id) };
  const first = await compact(record.event_id);
  assert.equal(first.status, 200);
  const after = { ...stored(record.event_id) };
  assert.equal(after.payload_codec, 'gzip-base64');
  assert.equal(first.body.compacted, true);
  assert.equal(first.body.before_bytes, Buffer.byteLength(before.payload_json));
  assert.equal(first.body.after_bytes, Buffer.byteLength(after.payload_json));
  assert.ok(Buffer.byteLength(after.payload_json) < Buffer.byteLength(before.payload_json));
  assert.equal(gunzipSync(Buffer.from(JSON.parse(after.payload_json), 'base64')).toString('utf8'), before.payload_json);
  for (const key of Object.keys(before).filter(key => !['payload_json', 'payload_codec', 'payload_bytes'].includes(key))) {
    assert.equal(after[key], before[key], key + ' must remain unchanged');
  }
  assert.equal(after.payload_bytes, Buffer.byteLength(before.payload_json));
  const retry = await compact(record.event_id);
  assert.equal(retry.status, 200);
  assert.equal(retry.body.compacted, false);
  assert.equal(retry.body.reason, 'already_compacted');
  assert.deepEqual({ ...stored(record.event_id) }, after);
  assert.deepEqual((await api('/v1/events')).body.events.map(originalFromWire), [record]);
});

test('legacy NULL fingerprints are left unchanged by compaction and duplicate delivery', async t => {
  const { api, seed, stored, compact } = fixture(t);
  const record = event('legacy-unhashed', 1);
  seed(record, { fingerprint: null, bytes: null });
  const before = { ...stored(record.event_id) };
  const result = await compact(record.event_id);
  assert.equal(result.status, 200);
  assert.equal(result.body.reason, 'legacy_hash_missing');
  assert.deepEqual({ ...stored(record.event_id) }, before);
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [record] } })).status, 200);
  const changed = { ...record, payload: { session: { draft: 'changed' } } };
  assert.equal((await api('/v1/events', { method: 'POST', body: { events: [changed] } })).status, 409);
  assert.deepEqual({ ...stored(record.event_id) }, before);
});

test('compaction authenticates and isolates workspaces, rejects broad requests, and skips non-sessions', async t => {
  const { seed, stored, compact, api } = fixture(t);
  const owned = event('owned-answer', 1, { correct: true }, 'phone', 'answer');
  const other = event('other-session', 1, undefined, 'other');
  seed(owned); seed(other);
  const otherBefore = { ...stored(other.event_id) };
  assert.equal((await compact(other.event_id)).status, 404);
  assert.equal((await compact(owned.event_id, { token: null })).status, 401);
  const skipped = await compact(owned.event_id);
  assert.equal(skipped.status, 200);
  assert.equal(skipped.body.reason, 'not_session');
  assert.equal((await compact('missing')).status, 404);
  for (const body of [{}, { event_id: 'owned-answer', all: true }, { event_id: ['owned-answer'] }, { event_id: '../escape' }]) {
    const result = await api('/v1/maintenance/compact-session', { method: 'POST', body });
    assert.equal(result.status, 400);
    assert.equal(result.body.error, 'invalid_compaction_request');
  }
  assert.deepEqual({ ...stored(other.event_id) }, otherBefore);
});

test('compaction CAS does not overwrite a concurrent successful compaction', async t => {
  const { seed, stored, compact, d1 } = fixture(t);
  const record = event('compact-race', 1);
  seed(record);
  const raw = canonical(record.payload), encoded = storedGzip(raw);
  let intercepted = false;
  d1.beforeRun = (sql) => {
    if (intercepted || !/^\s*UPDATE\s+events\b/i.test(sql)) return;
    intercepted = true;
    d1.db.prepare("UPDATE events SET payload_json=?,payload_codec='gzip-base64',payload_bytes=? WHERE event_id=?")
      .run(encoded, Buffer.byteLength(raw), record.event_id);
  };
  const result = await compact(record.event_id);
  assert.equal(result.status, 200);
  assert.equal(result.body.compacted, false);
  assert.equal(result.body.reason, 'already_compacted');
  assert.equal(intercepted, true, 'the test must interleave at the actual CAS update');
  assert.equal(stored(record.event_id).payload_json, encoded);
  assert.equal(stored(record.event_id).event_sha256, hash(canonical(record)));
});

test('compaction CAS guards the immutable row header', async t => {
  const { seed, stored, compact, d1 } = fixture(t);
  const record = event('changed-header', 1);
  seed(record);
  const raw = stored(record.event_id).payload_json;
  d1.beforeRun = sql => {
    if (/^\s*UPDATE\s+events\b/i.test(sql)) {
      d1.db.prepare('UPDATE events SET received_at=? WHERE event_id=?')
        .run('2026-11-20T01:00:00.000Z', record.event_id);
    }
  };
  assert.equal((await compact(record.event_id)).status, 409);
  assert.equal(stored(record.event_id).payload_json, raw);
  assert.equal(stored(record.event_id).payload_codec, 'json');
});

test('compaction rejects a storage readback that does not match the successful CAS', async t => {
  const { seed, compact, d1 } = fixture(t);
  const record = event('compaction-readback-mismatch', 1);
  seed(record);
  d1.db.exec(`CREATE TRIGGER synthesize_compaction_readback_error AFTER UPDATE ON events
    WHEN OLD.payload_codec='json' AND NEW.payload_codec='gzip-base64'
    BEGIN UPDATE events SET payload_bytes=payload_bytes+1 WHERE seq=NEW.seq; END;`);
  const result = await compact(record.event_id);
  assert.equal(result.status, 500);
  assert.equal(result.body.error, 'service_error');
  assert.equal('compacted' in result.body, false);
});

test('legacy conversion validates before replacing the only stored copy', async t => {
  const nativeCompression = globalThis.CompressionStream;
  t.after(() => { globalThis.CompressionStream = nativeCompression; });
  const payload = {session:{draft:'a'.repeat(6000)}};
  const wrong = canonical({session:{draft:'b'.repeat(6000)}});
  globalThis.CompressionStream = class {
    constructor() {
      return new TransformStream({
        transform() {},
        flush(controller) { controller.enqueue(gzipSync(Buffer.from(wrong))); },
      });
    }
  };
  const {api,seed,stored,compact} = fixture(t);
  const existing = event('existing-before-bad-encoding',1,payload);
  seed(existing);
  const before = {...stored(existing.event_id)};
  assert.equal((await compact(existing.event_id)).status,500);
  assert.deepEqual({...stored(existing.event_id)},before);
  const fresh = event('new-before-bad-encoding',2,payload);
  globalThis.CompressionStream = nativeCompression;
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[fresh]}})).status,200);
  assert.equal(stored(fresh.event_id).payload_codec,FRAME_CODEC);
  assert.deepEqual((await api('/v1/events?limit=500')).body.events.map(originalFromWire),[existing,fresh]);
});

test('storage bytes are emitted only when D1 supplies a nonnegative safe integer', async t => {
  for (const size of [undefined, -1, 3.5, NaN, Number.MAX_SAFE_INTEGER + 1, '123456']) {
    await t.test(String(size), async t => {
      const { api, seed, d1 } = fixture(t);
      seed(event('size-probe', 1));
      d1.reportedSize = size;
      const result = await api('/v1/events');
      assert.equal(result.status, 200);
      assert.equal('storage_bytes' in result.body, false);
    });
  }
  const { api, seed, d1 } = fixture(t);
  seed(event('valid-size-probe', 1));
  d1.reportedSize = 498352128;
  const result = await api('/v1/events');
  assert.equal(result.status, 200);
  assert.equal(result.body.storage_bytes, 498352128);
});

// A complete question deliberately includes grading, accent and audio identity,
// so storage savings cannot come from dropping any educational input.
function learningSnapshot(step,{questionCount=15,replaceQuestion=false}={}) {
  const questions = Array.from({length:questionCount},(_,i)=>({
    sense_id:`sense-${Math.floor(i/3)}`,word_id:`word-${Math.floor(i/3)}`,
    question:{id:`question-${i}`,kind:['recall','spelling','listening'][i%3],
      prompt:`请根据完整上下文作答 ${i}`,answer:`answer-${i}`,support_zh:'根据情境判断该义项的含义。',
      context:`The learner used answer-${i} in a clear everyday situation and explained the intended meaning.`,
      audio:`audio/sha256-${i}.mp3`,feedback:`answer-${i} 用于这一常见语境；同义词的使用范围不同。`,
      choices:[`answer-${i}`,'another plausible option','a third option','a fourth option'],
      accepted:[`answer-${i}`,`Answer-${i}`],accepted_by_accent:{us:[`answer-${i}`],uk:[`answer-${i}`]},
      alternatives:[`alternative-${i}`],version:3,case_sensitive:false,ignore_terminal_punctuation:true,
      meaning_answer:'准确的中文释义',meaning_choices:['准确的中文释义','另一释义','第三释义','第四释义']},
    retry:false,grading_content_version:'synthetic-v55',
  }));
  if(replaceQuestion) questions[2].question = {...questions[2].question,answer:'corrected-answer',audio:'audio/revised.mp3'};
  const attemptCount=Math.floor(step/3);
  const attempts=Array.from({length:attemptCount},(_,i)=>({
    event_id:`answer-event-${i}`,sense_id:`sense-${i%5}`,question_id:`question-${i%15}`,
    raw_answer:`answer-${i%15}`,outcome:i%7===0?'incorrect':'independent',recovered:false,
    feedback:`这一语境应使用 answer-${i%15}，请留意它和相近表达的区别。`,
  }));
  return {session:{id:'group-synthetic',generation_id:'initial',learning_day:'2026-11-20',
    sense_ids:Array.from({length:5},(_,i)=>`sense-${i}`),lesson_sense_ids:['sense-0','sense-1'],
    questions,direct_test:false,blind_test:false,target_disclosed:false,played_listening_questions:['question-2'],
    listening_protocol_version:1,listening_responses:{
      '2|question-2':{playback_started:true,context_playback_started:step>=3,legacy_exposed:false,conflict:false,
        locked_answer:'answer-2',word_audio_path:'audio/word-0-us.mp3',word_audio_sha256:'f'.repeat(64),word_audio_accent:'us'}},
    manual_continuation:false,content_version:'synthetic-v55',stage:step%3===1?'feedback':'quiz',
    index:Math.min(attemptCount,14),lesson_index:2,draft:step%3===2?'answer draft':'',meaning_draft:'',hinted:false,
    last_attempt:attempts.at(-1)??null,attempts,revealed_at:{'sense-0':attemptCount},
    revealed_at_event_ids:{'sense-0':`answer-event-${attemptCount-1}`},retry_counts:{'sense-0|listening':1},
    suspended:[],review_sense_ids:['sense-0'],required_kinds_by_sense:{'sense-0':['recall','spelling','listening']},
    completed_lesson_fingerprints:{'sense-0':'a'.repeat(64),'sense-1':'b'.repeat(64)}},
    observed_session_heads:step?[`snapshot-${step-1}`]:[],learning_day_config_version:1};
}
async function appendRecords(api,records,batchSize=25) {
  for(let offset=0;offset<records.length;offset+=batchSize) {
    const body={events:records.slice(offset,offset+batchSize)};
    assert.ok(Buffer.byteLength(JSON.stringify(body))<=1048576,'fixture must fit the real request limit');
    const response=await api('/v1/events',{method:'POST',body});
    if(response.status===413&&body.events.length>1) {
      assert.equal(response.body.error,'batch_requires_smaller_upload');
      // This is the existing SyncService fallback, not a new wire contract.
      for(const record of body.events) {
        const single=await api('/v1/events',{method:'POST',body:{events:[record]}});
        assert.equal(single.status,200,JSON.stringify(single.body));
        assert.equal(single.body.inserted,1);
      }
      continue;
    }
    assert.equal(response.status,200,JSON.stringify(response.body));
    assert.equal(response.body.inserted,body.events.length);
  }
}
async function allWire(api) {
  const result=[];let cursor=0;
  for(let pages=0;pages<100;pages++) {
    const page=await api(`/v1/events?limit=500&after=${cursor}`);
    assert.equal(page.status,200,JSON.stringify(page.body));
    result.push(...page.body.events);
    if(!page.body.has_more) return result;
    assert.ok(page.body.cursor>cursor);
    cursor=page.body.cursor;
  }
  assert.fail('unexpected unbounded pagination');
}

function anchorSession(api, eventId, anchorId, options = {}) {
  return api('/v1/maintenance/anchor-session', {method:'POST',anchorWrites:'enabled',
    body:{event_id:eventId,anchor_event_id:anchorId},...options});
}

function anchorPayload(id, step = 0) {
  return {extra:{enabled:false},session:{id, step, numbers:{2:'二',10:'十'},
    questions:Array.from({length:70}, (_, i) => ({id:i, prompt:`${i}: ${hash(`anchor-prompt-${i}`)} 语境`}))}};
}

test('anchored maintenance keeps exact mixed-codec wire, fingerprints and rollback reads', async t => {
  const {api,seed,stored,d1,compact,deduplicate,seedDag} = fixture(t);
  const anchor = event('anchor-original',1,anchorPayload('single-group'));
  const raw = event('anchor-target-raw',2,anchorPayload('single-group',1));
  const gzip = event('anchor-target-gzip',3,anchorPayload('single-group',2));
  gzip.payload.session.draft = '待复习🙂'.repeat(1700);
  const dag = event('anchor-target-dag',4,anchorPayload('single-group',3));
  seed(anchor); seed(raw); seed(gzip,{codec:'gzip-base64'});
  await seedDag(dag);
  const targets = [raw,gzip,dag];
  const before = targets.map(record => stored(record.event_id));
  assert.deepEqual(before.map(row => row.payload_codec),['json','gzip-base64','json-dag-v1']);
  const wireBefore = await api('/v1/events?limit=500');
  const anchorBefore = stored(anchor.event_id);
  const disabled = await anchorSession(api,raw.event_id,anchor.event_id,{anchorWrites:undefined});
  assert.equal(disabled.status,409);
  assert.equal(disabled.body.error,'anchor_writes_disabled');

  for (const [index, record] of targets.entries()) {
    const result = await anchorSession(api,record.event_id,anchor.event_id,{anchorWrites:'workspace:space'});
    assert.equal(result.status,200,JSON.stringify(result.body));
    assert.equal(result.body.compacted,true,JSON.stringify(result.body));
    assert.ok(result.body.event_after_bytes < result.body.event_before_bytes);
    const after = stored(record.event_id);
    assert.equal(after.payload_codec,'session-anchor-v1');
    assert.equal(after.payload_anchor_seq,anchorBefore.seq);
    assert.equal(after.payload_bytes,Buffer.byteLength(canonical(record.payload)));
    const representation = ['payload_anchor_seq','payload_json','payload_codec','payload_node_count','payload_node_bytes'];
    for (const field of Object.keys(after).filter(name => !representation.includes(name))) {
      assert.equal(after[field],before[index][field]);
    }
    const again = await anchorSession(api,record.event_id,anchor.event_id);
    assert.equal(again.body.reason,'already_anchored');
    assert.deepEqual(stored(record.event_id),after);
  }
  assert.equal(typeof JSON.parse(stored(gzip.event_id).payload_json).gzip,'string');
  assert.deepEqual(stored(anchor.event_id),anchorBefore);
  const wireAfter = await api('/v1/events?limit=500',{anchorWrites:undefined});
  assert.equal(wireAfter.text,wireBefore.text);
  assert.deepEqual(wireAfter.body.events.map(originalFromWire),[anchor,...targets]);
  for (const record of [anchor,...targets]) {
    const retry = await api('/v1/events',{method:'POST',body:{events:[record]}});
    assert.equal(retry.status,200);
    assert.equal(retry.body.inserted,0);
  }
  assert.equal((await compact(anchor.event_id)).body.reason,'referenced_full_anchor');
  assert.equal((await deduplicate(anchor.event_id)).body.reason,'referenced_full_anchor');
  assert.equal((await compact(raw.event_id)).body.reason,'already_compacted');
  assert.equal((await deduplicate(raw.event_id)).body.reason,'already_compacted');
  assert.throws(() => d1.db.prepare('DELETE FROM events WHERE seq=?').run(anchorBefore.seq),/FOREIGN KEY/);
  assert.throws(() => d1.db.prepare('UPDATE events SET payload_json=? WHERE seq=?').run('{}',anchorBefore.seq),/session_anchor_is_referenced/);
});

test('anchor compaction enforces workspace, group, generation, direct anchors and cohort size', async t => {
  const {api,seed,stored,tokens} = fixture(t);
  const fallback = event('earlier-full',1,anchorPayload('same'));
  const anchor = event('shared-full',2,anchorPayload('same'));
  const wrongGroup = event('wrong-group',3,anchorPayload('elsewhere'));
  const wrongGeneration = {...event('wrong-generation',4,anchorPayload('same')),generation_id:'other-generation'};
  const other = event('foreign-anchor',1,anchorPayload('same'),'other');
  const source = event('eligible-source',5,anchorPayload('same',1));
  const legacy = event('legacy-no-hash',6,anchorPayload('same',2));
  for (const record of [fallback,anchor,wrongGroup,wrongGeneration,other,source]) seed(record);
  seed(legacy,{fingerprint:null});
  assert.equal((await anchorSession(api,source.event_id,other.event_id)).status,404);
  assert.equal((await anchorSession(api,source.event_id,wrongGroup.event_id)).status,409);
  assert.equal((await anchorSession(api,source.event_id,wrongGeneration.event_id)).status,409);
  assert.equal((await anchorSession(api,source.event_id,anchor.event_id,{token:tokens.other})).status,404);
  assert.equal((await anchorSession(api,anchor.event_id,source.event_id)).status,409);
  assert.equal((await anchorSession(api,legacy.event_id,anchor.event_id)).body.reason,'legacy_hash_missing');
  assert.equal((await anchorSession(api,source.event_id,anchor.event_id)).body.compacted,true);
  assert.equal((await anchorSession(api,source.event_id,fallback.event_id)).status,409);
  assert.equal((await anchorSession(api,anchor.event_id,fallback.event_id)).body.reason,'referenced_full_anchor');
  for (let index = 0; index < 11; index++) {
    const target = event(`bounded-${index}`,index+10,anchorPayload('same',index+3));
    seed(target);
    assert.equal((await anchorSession(api,target.event_id,source.event_id)).status,409);
    const result = await anchorSession(api,target.event_id,anchor.event_id);
    assert.equal(result.status,index < 10 ? 200 : 409,JSON.stringify(result.body));
    assert.equal(stored(target.event_id).payload_anchor_seq,index < 10 ? stored(anchor.event_id).seq : null);
  }
});

test('stale anchor CAS writes nothing; corrupt anchored rows fail before returning a cursor', async t => {
  const {api,seed,stored,d1} = fixture(t);
  const anchor = event('cas-anchor',1,anchorPayload('same'));
  const target = event('cas-target',2,anchorPayload('same',1));
  seed(anchor); seed(target);
  const before = stored(target.event_id);
  d1.beforeRun = sql => {
    if (!sql.includes('SET payload_json=?,payload_codec=?,payload_anchor_seq=?')) return;
    d1.beforeRun = null;
    d1.db.prepare('UPDATE events SET received_at=? WHERE event_id=?').run('2026-11-21T00:00:00.000Z',anchor.event_id);
  };
  assert.equal((await anchorSession(api,target.event_id,anchor.event_id)).status,409);
  assert.deepEqual(stored(target.event_id),before);
  assert.equal((await anchorSession(api,target.event_id,anchor.event_id)).body.compacted,true);
  d1.db.prepare('UPDATE events SET payload_json=? WHERE event_id=?')
    .run(canonical({patch:[{extra:{enabled:false}},[],{step:[0,2]}]}),target.event_id);
  const response = await api(`/v1/events?after=${stored(anchor.event_id).seq}`);
  assert.equal(response.status,500);
  assert.equal(response.body.error,'service_error');
  assert.equal('cursor' in response.body,false);
});

test('one D1 read budgets distinct anchors before fetching their bodies', async t => {
  const {api,seed,stored,d1} = fixture(t);
  const payload = (id, large) => ({session:{id,kept:'x'.repeat(4000),...(large?{removed:'z'.repeat(105000)}:{})}});
  const firstAnchor = event('budget-anchor-first',1,payload('group-one',true));
  const secondAnchor = event('budget-anchor-second',2,payload('group-two',true));
  const first = event('budget-first',3,payload('group-one',false));
  const second = event('budget-second',4,payload('group-two',false));
  for (const record of [firstAnchor,secondAnchor,first,second]) seed(record);
  for (const [target,anchor] of [[first,firstAnchor],[second,secondAnchor]]) {
    assert.equal((await anchorSession(api,target.event_id,anchor.event_id)).body.compacted,true);
  }
  d1.roundTrips=0;
  const page = await api(`/v1/events?after=${stored(secondAnchor.event_id).seq}&limit=500`);
  assert.equal(page.status,200);
  assert.deepEqual(page.body.events.map(originalFromWire),[first]);
  assert.equal(page.body.has_more,true);
  assert.equal(d1.roundTrips,1);
  const tail = await api(`/v1/events?after=${page.body.cursor}&limit=500`);
  assert.equal(tail.status,200);
  assert.deepEqual(tail.body.events.map(originalFromWire),[second]);
  assert.ok(tail.body.cursor > page.body.cursor);
  assert.equal(tail.body.has_more,false);
});

test('DAG round-trips mixed codecs, literal reference-like JSON, frozen questions and every intermediate state',async t=>{
  const {api,seed,stored,d1,seedDag}=fixture(t);
  const plain=event('plain-before-dag',1,{answer:'旧记录'},'phone','answer');
  const gzip=event('gzip-before-dag',2);
  seed(plain);seed(gzip,{codec:'gzip-base64'});
  const records=Array.from({length:12},(_,i)=>event(`snapshot-${i}`,i+3,learningSnapshot(i,{replaceQuestion:i>=6})));
  records[0].payload.reference_lookalikes={literal:['r','f'.repeat(64)],$ref:'not-a-storage-reference',
    nested:['o',[['a',['v','user value']]]],__special:'👩🏽‍🏫 café',
    ...JSON.parse('{"__proto__":{"preserve":"own property"}}')};
  for (const record of records) await seedDag(record);
  const wire=await allWire(api);
  assert.deepEqual(wire.map(originalFromWire),[plain,gzip,...records]);
  for(const record of records) {
    const row=stored(record.event_id);
    assert.equal(row.payload_codec,'json-dag-v1');
    assert.equal(row.payload_bytes,Buffer.byteLength(canonical(record.payload)));
    assert.equal(row.event_sha256,hash(canonical(record)));
  }
  const questionNodes=matchingNodes(d1,records[0].payload.session.questions);
  const changedNodes=matchingNodes(d1,records[6].payload.session.questions);
  assert.equal(questionNodes.length,1);assert.equal(changedNodes.length,1);
  assert.notEqual(changedNodes[0].node_sha256,questionNodes[0].node_sha256);
  assert.equal((await api('/v1/events')).body.capabilities.session_component_codec,'json-dag-v1');
});

test('oversized structural batches fail before storage and existing single-event fallback preserves all records',async t=>{
  const {api,d1}=fixture(t);
  const records=Array.from({length:5},(_,i)=>event(`backpressure-${i}`,i+1,({...learningSnapshot(i), padding:randomBytes(8500).toString('base64')})));
  const body={events:records};assert.ok(Buffer.byteLength(JSON.stringify(body))>49152);
  const response=await api('/v1/events',{method:'POST',body});
  assert.equal(response.status,413);assert.equal(response.body.error,'batch_requires_smaller_upload');
  assert.equal(response.body.capabilities.event_upload_bytes,49152);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM events').get().n,0);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n,0);
  assert.equal(d1.queries.length,1,'only auth, no event hash or node/storage SQL');
  await appendRecords(api,records);
  assert.deepEqual((await allWire(api)).map(originalFromWire),records);
});

test('history carriers reuse snapshot components and imported originals retain conflict semantics',async t=>{
  const {api,d1,stored,seedDag}=fixture(t);
  const original=event('original-dag',1,learningSnapshot(8),'windows');
  await seedDag({...original,device_id:'phone'});
  // Use the exact live original with a reserved windows origin in its carrier.
  const source=event('windows-original',1,learningSnapshot(8),'windows');
  await seedDag(source);
  const count=d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n;
  const bytesBefore=d1.db.prepare('SELECT SUM(length(CAST(node_json AS BLOB))) n FROM session_payload_nodes').get().n;
  const carrier=event('carrier-dag',2,{format:1,events:[source]},'phone','history_imported');
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[carrier]}})).status,200);
  assert.equal(stored(carrier.event_id).payload_codec,'json-dag-v1');
  assert.ok(d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n-count<8,'carrier must reference existing questions/session components');
  const bytesAfter=d1.db.prepare('SELECT SUM(length(CAST(node_json AS BLOB))) n FROM session_payload_nodes').get().n;
  assert.ok(bytesAfter-bytesBefore<Buffer.byteLength(canonical(source.payload))/2,'a small history carrier must not inline a duplicate complete question list');
  const nodes=d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all();
  const badSource={...source,payload:learningSnapshot(9)};
  const badCarrier=event('bad-dag-carrier',3,{format:1,events:[badSource]},'phone','history_imported');
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[badCarrier]}})).status,409);
  assert.equal(stored(badCarrier.event_id),undefined);
  assert.deepEqual(d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all(),nodes);
  assert.deepEqual((await allWire(api)).map(originalFromWire),[{...original,device_id:'phone'},source,carrier]);
});

test('missing, corrupt, cyclic, excessive and foreign-workspace DAG components fail without a cursor',async t=>{
  for(const damage of ['missing','corrupt','same_length_corrupt','cycle','invalid_tag','oversize','foreign_workspace','event_hash','null_event_hash','payload_size']) {
    await t.test(damage,async t=>{
      const {api,d1,stored,seedDag}=fixture(t);
      const record=event('damage-dag',1,learningSnapshot(8));
      await seedDag(record);
      const root=firstReference(JSON.parse(stored(record.event_id).payload_json));
      if(damage==='missing') d1.db.prepare('DELETE FROM session_payload_nodes WHERE node_sha256=?').run(root);
      if(damage==='corrupt') d1.db.prepare('UPDATE session_payload_nodes SET node_json=? WHERE node_sha256=?').run(JSON.stringify(['v',{changed:'wrong'}]),root);
      if(damage==='same_length_corrupt') {
        const node=d1.db.prepare('SELECT node_sha256,node_json FROM session_payload_nodes WHERE instr(node_json,?)>0').get('"attempts"');
        assert.ok(node,'the field-schema node is the intended corruption target');
        d1.db.prepare('UPDATE session_payload_nodes SET node_json=? WHERE node_sha256=?').run(node.node_json.replace('attempts','attxmps'),node.node_sha256);
      }
      if(damage==='cycle') d1.db.prepare('UPDATE session_payload_nodes SET node_json=? WHERE node_sha256=?').run(JSON.stringify(['r',root]),root);
      if(damage==='invalid_tag') d1.db.prepare('UPDATE session_payload_nodes SET node_json=? WHERE node_sha256=?').run('["unexpected",{}]',root);
      if(damage==='oversize') d1.db.prepare('UPDATE session_payload_nodes SET node_json=? WHERE node_sha256=?').run(JSON.stringify(['c',Array.from({length:9},()=>['v',[]])]),root);
      if(damage==='foreign_workspace') d1.db.prepare("UPDATE session_payload_nodes SET workspace_id='other-space' WHERE node_sha256=?").run(root);
      if(damage==='event_hash') d1.db.prepare('UPDATE events SET event_sha256=?').run('0'.repeat(64));
      if(damage==='null_event_hash') d1.db.exec('UPDATE events SET event_sha256=NULL');
      if(damage==='payload_size') d1.db.exec('UPDATE events SET payload_bytes=payload_bytes+1');
      const result=await api('/v1/events?limit=500');
      assert.equal(result.status,500);
      assert.equal('cursor' in result.body,false);
      assert.equal('events' in result.body,false);
    });
  }
});

test('structural maintenance is exact, authenticated, idempotent and supports gzip carriers',async t=>{
  const {api,seed,stored,deduplicate,d1,tokens}=fixture(t);
  const source=event('maintenance-session',1,learningSnapshot(8));
  const carrier=event('maintenance-carrier',2,{format:1,events:[source]},'phone','history_imported');
  seed(source,{codec:'gzip-base64'});seed(carrier,{codec:'gzip-base64'});
  for(const record of [source,carrier]) {
    const before={...stored(record.event_id)};
    const first=await deduplicate(record.event_id);
    assert.equal(first.status,200,JSON.stringify(first.body));assert.equal(first.body.compacted,true);
    const after={...stored(record.event_id)};
    for(const key of Object.keys(before).filter(key=>!['payload_codec','payload_json','payload_node_count','payload_node_bytes'].includes(key))) assert.equal(after[key],before[key]);
    const nodes=d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all();
    assert.equal((await deduplicate(record.event_id)).body.reason,'already_deduplicated');
    assert.deepEqual({...stored(record.event_id)},after);
    assert.deepEqual(d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all(),nodes);
    assert.equal((await deduplicate(record.event_id,{token:null})).status,401);
    assert.equal((await deduplicate(record.event_id,{token:tokens.other})).status,404);
  }
  for(const body of [{}, {event_id:source.event_id,all:true},{event_id:'*'}]) {
    assert.equal((await api('/v1/maintenance/deduplicate-session',{method:'POST',body})).status,400);
  }
  assert.deepEqual((await allWire(api)).map(originalFromWire),[source,carrier]);
});

test('structural maintenance leaves noncanonical legacy bytes and NULL fingerprints unchanged',async t=>{
  const {api,seed,stored,deduplicate,d1}=fixture(t);
  const noncanonical=event('legacy-spaced',1,{session:{draft:'原有空白'}});
  const missingHash=event('legacy-hash-null-dag',2,learningSnapshot(8));
  seed(noncanonical);seed(missingHash,{fingerprint:null,bytes:null});
  const text=JSON.stringify(noncanonical.payload,null,2);
  d1.db.prepare('UPDATE events SET payload_json=?,payload_bytes=? WHERE event_id=?').run(text,Buffer.byteLength(text),noncanonical.event_id);
  for(const [record,reason] of [[noncanonical,'noncanonical_legacy'],[missingHash,'legacy_hash_missing']]) {
    const before={...stored(record.event_id)};
    assert.equal((await deduplicate(record.event_id)).body.reason,reason);
    assert.deepEqual({...stored(record.event_id)},before);
  }
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n,0);
  assert.deepEqual((await api('/v1/events?limit=500')).body.events.map(originalFromWire),[noncanonical,missingHash]);
});

test('structural maintenance CAS guards all original coordinates and does not insert nodes after a lost race',async t=>{
  const {seed,stored,deduplicate,d1}=fixture(t);
  const record=event('dedup-changed-header',1,learningSnapshot(8));seed(record);
  const before={...stored(record.event_id)};
  let intercepted=false;
  d1.beforeRun=sql=>{
    if(intercepted||!/^INSERT INTO session_payload_nodes/.test(sql)) return;
    intercepted=true;
    d1.db.prepare('UPDATE events SET received_at=? WHERE event_id=?').run('2026-11-20T02:00:00.000Z',record.event_id);
  };
  assert.equal((await deduplicate(record.event_id)).status,409);
  assert.equal(intercepted,true);
  assert.equal(stored(record.event_id).payload_json,before.payload_json);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n,0);
});

test('component conflicts roll back every new event and imported fingerprint',async t=>{
  const {api,d1,stored,seedDag}=fixture(t);
  const first=event('node-conflict-first',1,learningSnapshot(0));await seedDag(first);
  const root=firstReference(JSON.parse(stored(first.event_id).payload_json));
  d1.db.prepare('UPDATE session_payload_nodes SET node_json=? WHERE node_sha256=?').run('["v",null]',root);
  const before=d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all();
  const repeated=event('node-conflict-second',2,learningSnapshot(0));
  const source=event('node-conflict-original',1,learningSnapshot(0),'windows');
  const carrier=event('node-conflict-carrier',3,{format:1,events:[source]},'phone','history_imported');
  const result=await api('/v1/events',{method:'POST',body:{events:[repeated,carrier]}});
  assert.equal(result.status,500);
  assert.equal(stored(repeated.event_id),undefined);assert.equal(stored(carrier.event_id),undefined);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM imported_events').get().n,0);
  assert.deepEqual(d1.db.prepare('SELECT * FROM session_payload_nodes ORDER BY node_sha256').all(),before);
});

test('conservative component budgets shorten pages while preserving a consecutive advancing cursor',async t=>{
  const {api,d1,seedDag}=fixture(t);
  const records=Array.from({length:3},(_,i)=>event(`budget-${i}`,i+1,learningSnapshot(i)));
  for(const record of records) await seedDag(record);
  d1.db.exec("UPDATE events SET payload_node_count=8192,payload_node_bytes=8388608 WHERE payload_codec='json-dag-v1'");
  const first=await api('/v1/events?limit=500');
  assert.equal(first.status,200);assert.equal(first.body.events.length,1);assert.equal(first.body.has_more,true);
  const second=await api(`/v1/events?limit=500&after=${first.body.cursor}`);
  assert.equal(second.status,200);assert.equal(second.body.events.length,1);assert.ok(second.body.cursor>first.body.cursor);
  assert.deepEqual((await allWire(api)).map(originalFromWire),records);
});

test('canonical source splitting retains escaped delimiters, integer keys and array chunk boundaries',async t=>{
  const {api}=fixture(t);
  const literals=['"}],[\\\\\\" end\\','[brackets] {braces},: 中文 👩🏽‍🏫','"'.repeat(70),'\\'.repeat(70),
    1e-7,1e22,-0.125,true,false,null,'\u0000\n\t\r'];
  const lengths=[0,1,7,8,9,63,64,65,127];
  const records=lengths.map((length,i)=>event(`source-span-${i}`,i+1,{session:{
    field:Object.fromEntries([['9',literals[i%literals.length]],['10',{escaped:literals[(i+1)%literals.length]}],
      ['1','prefix'.repeat(40)],['__proto__',{own:'literal property'}]]),
    values:Array.from({length},(_,j)=>({text:literals[j%literals.length],list:literals.slice(0,j%literals.length)})),
    suffix:'backslash before quote: \\" and closing delimiters: }],',
  }}));
  await appendRecords(api,records,3);
  assert.deepEqual((await allWire(api)).map(originalFromWire),records);
});

test('optimized reader retains existing reference-root DAG rows and mixed canonical key orders',async t=>{
  const {api,d1,seed}=fixture(t);
  const old=event('previous-ref-root',1,learningSnapshot(4));seed(old);
  const text=canonical(old.payload),id=hash(text),node=JSON.stringify(['v',old.payload]);
  d1.db.prepare('INSERT INTO session_payload_nodes VALUES(?,?,?,?)').run('space',id,node,Buffer.byteLength(text));
  d1.db.prepare("UPDATE events SET payload_codec='json-dag-v1',payload_json=?,payload_node_count=1,payload_node_bytes=? WHERE event_id=?")
    .run(JSON.stringify(['r',id]),Buffer.byteLength(node),old.event_id);
  const first=event('canonical-memo-a',2,learningSnapshot(5));
  const second=event('canonical-memo-b',3,learningSnapshot(5));
  second.payload.session.questions=second.payload.session.questions.map(question=>Object.fromEntries(Object.entries(question).reverse()));
  const third=event('canonical-memo-hit',4,learningSnapshot(5));
  await appendRecords(api,[first,second,third]);
  assert.deepEqual((await allWire(api)).map(originalFromWire),[old,first,second,third]);
  for(const record of [first,second,third]) {
    assert.equal(d1.db.prepare('SELECT event_sha256 h FROM events WHERE event_id=?').get(record.event_id).h,hash(canonical(record)));
  }
});

test('new inline manifests coexist with deployed legacy question-array/object references without collisions',async t=>{
  const {api,d1,seed,stored}=fixture(t);
  const old=event('deployed-object-ref-snapshot',1,learningSnapshot(9));seed(old);
  const memo=new Map(),legacyRows=[];
  // The deployed encoder interned large objects as well as arrays. Reproduce
  // its actual tagged grammar and SHA(canonical original value) identities.
  function legacyEncode(value) {
    const text=canonical(value);
    if(Buffer.byteLength(text)<160) return ['v',value];
    if(memo.has(text)) return memo.get(text);
    let encoded;
    if(Array.isArray(value)) {
      if(value.length>8) {
        let span=8;while(Math.ceil(value.length/span)>8) span*=8;
        const children=[];for(let i=0;i<value.length;i+=span) children.push(legacyEncode(value.slice(i,i+span)));
        encoded=['c',children];
      } else encoded=['a',value.map(legacyEncode)];
    } else if(value!==null&&typeof value==='object') {
      const keys=Object.keys(value).sort();encoded=['o',[legacyEncode(keys),keys.map(key=>legacyEncode(value[key]))]];
    } else encoded=['v',value];
    const node_sha256=hash(text),node_json=JSON.stringify(encoded),canonical_bytes=Buffer.byteLength(text);
    d1.db.prepare('INSERT INTO session_payload_nodes VALUES(?,?,?,?)').run('space',node_sha256,node_json,canonical_bytes);
    legacyRows.push({node_sha256,node_json,canonical_bytes});
    const reference=['r',node_sha256];memo.set(text,reference);return reference;
  }
  const root=legacyEncode(old.payload);
  const totalBytes=legacyRows.reduce((bytes,row)=>bytes+Buffer.byteLength(row.node_json),0);
  d1.db.prepare("UPDATE events SET payload_codec='json-dag-v1',payload_json=?,payload_node_count=?,payload_node_bytes=? WHERE event_id=?")
    .run(JSON.stringify(root),legacyRows.length,totalBytes,old.event_id);
  const oldArrayId=hash(canonical(old.payload.session.questions));
  assert.ok(legacyRows.some(row=>row.node_sha256===oldArrayId));
  const originalRows=legacyRows.map(row=>({...row})),originalEvent={...stored(old.event_id)};
  const fresh=event('new-inline-same-questions',2,learningSnapshot(10));
  await appendRecords(api,[fresh]);
  assert.equal(stored(fresh.event_id).payload_codec,FRAME_CODEC);
  assert.deepEqual({...stored(old.event_id)},originalEvent);
  for(const row of originalRows) {
    const actual=d1.db.prepare('SELECT node_sha256,node_json,canonical_bytes FROM session_payload_nodes WHERE workspace_id=? AND node_sha256=?').get('space',row.node_sha256);
    assert.deepEqual({...actual},row);
  }
  const definition=canonical({questions:old.payload.session.questions});
  const parts=d1.db.prepare('SELECT node_sha256 FROM session_payload_nodes').all();
  assert.ok(parts.some(row=>row.node_sha256===oldArrayId));
  assert.ok(!legacyRows.some(row=>row.node_sha256===hash(FRAME_HASH_DOMAIN+definition)));
  assert.ok(d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n>legacyRows.length);
  const count=d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n;
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[fresh]}})).status,200);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM session_payload_nodes').get().n,count);
  assert.deepEqual((await allWire(api)).map(originalFromWire),[old,fresh]);
});

test('192KiB pages preserve a consecutive complete mixed-codec history and original events',async t=>{
  const {api,seed,d1}=fixture(t);
  const records=Array.from({length:24},(_,i)=>event(`bounded-read-${i}`,i+1,{
    ...learningSnapshot(i),legacy_padding:'历史语境与学习记录。'.repeat(320),
  }));
  for(const record of records.slice(0,4)) seed(record);
  for(const record of records.slice(4,8)) seed(record,{codec:'gzip-base64'});
  for(const record of records.slice(8,10)) {
    seed(record);
    const text=canonical(record.payload),id=hash(text),node=JSON.stringify(['v',record.payload]);
    d1.db.prepare('INSERT INTO session_payload_nodes VALUES(?,?,?,?)').run('space',id,node,Buffer.byteLength(text));
    d1.db.prepare("UPDATE events SET payload_codec='json-dag-v1',payload_json=?,payload_node_count=1,payload_node_bytes=? WHERE event_id=?")
      .run(JSON.stringify(['r',id]),Buffer.byteLength(node),record.event_id);
  }
  await appendRecords(api,records.slice(10));
  const wire=[];let cursor=0,pages=0;
  while(true) {
    const page=await api(`/v1/events?limit=500&after=${cursor}`);
    assert.equal(page.status,200);assert.ok(page.body.events.length>0);
    assert.ok(Buffer.byteLength(JSON.stringify(page.body.events))<=196608,'every normal page respects the decoded UTF8 work budget');
    for(const item of page.body.events) {assert.equal(item.seq,++cursor);wire.push(item);}
    assert.equal(page.body.cursor,cursor);pages++;
    if(!page.body.has_more) break;
    assert.ok(pages<10,'each page must make finite consecutive progress');
  }
  assert.ok(pages>=3,'fixture must cross multiple bounded pages');
  assert.deepEqual(wire.map(originalFromWire),records);
  const final=await api(`/v1/events?limit=500&after=${cursor}`);
  assert.deepEqual(final.body.events,[]);assert.equal(final.body.cursor,cursor);assert.equal(final.body.has_more,false);
});


test('complete small sync tail with a shared anchor takes one D1 round trip', async t => {
  const { api, seed, stored, d1, tokens } = fixture(t);
  const anchor = event('fast-anchor',1,anchorPayload('fast-group'));
  const first = event('fast-first',2,anchorPayload('fast-group',1));
  const second = event('fast-second',3,anchorPayload('fast-group',2));
  for (const row of [anchor,first,second]) seed(row);
  assert.equal((await anchorSession(api,first.event_id,anchor.event_id)).body.compacted,true);
  assert.equal((await anchorSession(api,second.event_id,anchor.event_id)).body.compacted,true);
  seed(event('other-workspace-event',1,{private:true},'other','answer'));

  const path = '/v1/events?limit=500&after=' + stored(anchor.event_id).seq;
  const baseline = await api(path);
  const initialTrips = d1.roundTrips;
  const fast = await api(path,{ fastRead:'enabled' });
  assert.equal(d1.roundTrips-initialTrips,1);
  assert.deepEqual(fast.body,baseline.body);
  assert.deepEqual(fast.body.events.map(originalFromWire),[first,second]);
  const emptyStart = d1.roundTrips;
  const empty = await api(path.replace(/[0-9]+$/,fast.body.cursor),{fastRead:'enabled'});
  assert.equal(d1.roundTrips-emptyStart,1);
  assert.deepEqual(empty.body.events,[]);
  assert.equal(empty.body.cursor,fast.body.cursor);
  assert.equal((await api(path,{fastRead:'enabled',token:tokens.other})).body.events.length,1);

  const page = await api(path.replace('limit=500','limit=1'),{fastRead:'enabled'});
  assert.equal(page.body.has_more,true);
  assert.deepEqual(page.body.events.map(originalFromWire),[first]);

  d1.db.prepare('UPDATE devices SET enabled=0 WHERE device_id=?').run('phone');
  assert.equal((await api(path,{fastRead:'enabled'})).status,401);
});

test('aged event archives keep the exact wire, idempotence and workspace boundary', async t => {
  const { api, seed, stored, d1, tokens, deduplicate } = fixture(t);
  const prompt = randomBytes(700).toString('base64') + '区分相似词义 👩🏽‍🏫';
  const records = Array.from({length:19}, (_, i) => event(`archive-${i}`, i+1,
    {session:{id:'archive-session', prompt, progress:i, options:{'10':'a','2':'b'}}}));
  for (const record of records) seed(record,{codec:'gzip-base64'});
  assert.equal((await anchorSession(api,records[1].event_id,records[0].event_id)).body.compacted,true);
  assert.equal((await deduplicate(records[2].event_id)).status,200);
  const foreign = event('separate-archive',1,{prompt},'other','answer');
  seed(foreign);
  const old = event('legacy-without-hash',20,{prompt},'phone','answer');
  seed(old,{fingerprint:null});
  const fresh = event('recent-archive',21,{prompt},'phone','answer');
  seed(fresh);
  d1.db.prepare('UPDATE events SET received_at=? WHERE event_id=?')
    .run('2026-11-23T00:00:00.000Z',fresh.event_id);
  const path = '/v1/events?after=0&limit=500';
  const before = await api(path);
  const scheduled = { scheduledTime: Date.parse('2026-11-24T00:00:00.000Z') };
  const env = { DB:d1, EVENT_ARCHIVE_WRITES:'enabled' };
  await worker.scheduled(scheduled,env);
  assert.equal(stored(records[0].event_id).payload_codec,'gzip-base64','referenced anchor is retained for this pass');
  assert.equal(stored(records[1].event_id).payload_codec,'event-archive-v1');
  assert.equal(stored(records[2].event_id).payload_codec,'event-archive-v1');
  assert.equal(stored(old.event_id).event_sha256,null);
  assert.equal(stored(fresh.event_id).payload_codec,'json');
  const after = await api(path,{fastRead:'enabled'});
  assert.equal(after.status,200);
  assert.equal(after.text,before.text);
  assert.deepEqual((await api(path,{token:tokens.other})).body.events.map(originalFromWire),[foreign]);
  const repeat = await api('/v1/events',{method:'POST',body:{events:[records[1]]}});
  assert.equal(repeat.status,200);
  assert.equal(repeat.body.inserted,0);
  const conflict = await api('/v1/events',{method:'POST',body:{events:[
    {...records[1],payload:{...records[1].payload,other:true}},
  ]}});
  assert.equal(conflict.status,409);
  assert.equal(d1.db.prepare('PRAGMA foreign_key_check').all().length,0);

  const id = JSON.parse(stored(records[1].event_id).payload_json);
  d1.db.prepare('UPDATE event_payload_archives SET compressed=? WHERE archive_id=?')
    .run(new Uint8Array([1,2,3]),id);
  assert.equal((await api(path)).status,500);
});

test('external archives commit before publishing and roll to the next capacity slot', async t => {
  const { api, seed, stored, d1 } = fixture(t);
  const makeStore = () => {
    const store = new D1(t);
    store.db.exec('DROP TABLE event_payload_archives');
    store.db.exec(readFileSync(new URL('../archive_store.sql',import.meta.url),'utf8'));
    return store;
  };
  const full = makeStore(), target = makeStore();
  full.reportedSize = 400000000;
  const archives = { ARCHIVE_DB_1:full, ARCHIVE_DB_2:target };
  const prompt = randomBytes(1500).toString('base64');
  const records = Array.from({length:16},(_,i)=>event(`external-${i}`,i+1,
    {session:{id:'external',prompt,progress:i}}));
  for (const record of records) seed(record,{codec:'gzip-base64'});
  const path = '/v1/events?after=0&limit=500';
  const before = await api(path);
  const scheduled = { scheduledTime: Date.parse('2026-11-25T00:02:00.000Z') };
  const env = { DB:d1, EVENT_ARCHIVE_WRITES:'enabled', ...archives };
  d1.beforeRun = sql => { if (sql.startsWith('UPDATE events SET payload_json=?')) throw Error('interrupted publish'); };
  await assert.rejects(worker.scheduled(scheduled,env),/interrupted publish/);
  const count = store => store.db.prepare('SELECT count(*) AS n FROM event_payload_archives').get().n;
  assert.equal(count(target),1);
  assert.equal(count(full),0);
  assert.equal((await api(path)).text,before.text);
  d1.beforeRun = null;
  await worker.scheduled(scheduled,env);
  assert.equal(count(target),1,'retry must reuse the durable archive body');
  assert.equal(count(d1),0,'cold compressed bytes stay out of the primary');
  assert.match(JSON.parse(stored(records[0].event_id).payload_json),/^2:[a-f0-9]{64}$/);
  assert.equal((await api(path,{archives})).text,before.text);
  assert.equal((await api(path)).status,500,'an absent archive binding cannot skip history');
});

test('protocol 3 accepts only framed sessions and preserves immutable checkpoints', async t => {
  const {api,d1,stored,tokens} = fixture(t);
  const options = {componentWrites:'disabled'};
  const question = {prompt:'如何区分 🧩 '+randomBytes(3400).toString('base64'), choices:['A','B'], version:4};
  const attempt = {event_id:'proof-id', raw_answer:'原答案', outcome:'hinted', feedback:'先回顾，再复测。'};
  const payload = index => ({observed_session_heads:{phone:index}, session:{id:'frame-example', index,
    questions:[question], attempts:index===0?[]:[attempt], last_attempt:index===0?null:attempt,
    sense_ids:['definition-a'], listening_responses:{'1|q':{locked_answer:'unchanged'}}}});
  const oldClient = event('legacy-frame',1,payload(0));
  const next = event('compact-frame',2,payload(1));
  const third = event('compact-frame-3',3,payload(2));
  const send = (path,body,extra={}) => api(path,{...options,method:'POST',body,...extra});
  assert.equal((await send('/v1/events',{events:[oldClient]},{protocol:2,rawWire:true})).status,426);
  const rejected=await send('/v1/events',{events:[oldClient]},{rawWire:true});
  assert.equal(rejected.status,400);
  assert.equal(rejected.body.error,'session_frame_required');
  assert.equal(stored(oldClient.event_id),undefined);
  assert.equal((await send('/v1/events',{events:[oldClient]})).status,200);
  assert.equal(stored(oldClient.event_id).payload_codec,FRAME_CODEC);
  assert.ok(!stored(oldClient.event_id).payload_json.includes(question.prompt));
  const parts = new Map();
  const packed = async record => ({...record,payload:await splitSessionFrame(record.payload,value=>{
    const text=canonical(value), id=hash(FRAME_HASH_DOMAIN+text);
    parts.set(id,text);
    return id;
  })});
  const nextPacked=await packed(next);
  const known=JSON.parse(stored(oldClient.event_id).payload_json)[1];
  assert.ok(parts.delete(known),'identical questions resolve to the same id');
  assert.equal(parts.size,1,'last attempt and cumulative attempt refer to the same body');
  const ack=await send('/v1/events',{events:[nextPacked],parts:[...parts]});
  assert.equal(ack.status,200);
  parts.clear();
  const thirdPacked=await packed(third);
  assert.equal((await send('/v1/events',{events:[thirdPacked],parts:[]})).status,200);
  const repeat=await send('/v1/events',{events:[next]});
  assert.equal(repeat.status,200);
  assert.equal(repeat.body.inserted,0);
  assert.equal(stored(next.event_id).event_sha256,hash(canonical(next)));
  assert.equal(d1.db.prepare('SELECT count(*) AS n FROM session_payload_nodes').get().n,2);
  const page=await api('/v1/events?after=0',{fastRead:'enabled'});
  assert.equal(page.status,200);
  assert.deepEqual(page.body.events.map(originalFromWire),[oldClient,next,third]);
  const denied=await send('/v1/events',{events:[{...thirdPacked,
    event_id:'wrong-workspace',device_id:'other',device_seq:1}],parts:[]},{token:tokens.other});
  assert.equal(denied.status,409);
  assert.equal(denied.body.error,'session_part_missing');
  const conflict=await send('/v1/events',{events:[{...next,payload:payload(8)}]});
  assert.equal(conflict.status,409);
  const more=Array.from({length:15},(_,i)=>event(`frame-extra-${i}`,i+4,payload(i+3)));
  for (const record of more) assert.equal((await send('/v1/events',{events:[record]})).status,200);
  const time = Date.parse('2026-11-27T04:02:00.000Z');
  d1.db.prepare("UPDATE events SET received_at=? WHERE event_id LIKE '%frame%'").run(stamp);
  await worker.scheduled({scheduledTime:time},{DB:d1,EVENT_ARCHIVE_WRITES:'enabled'});
  assert.equal(stored(next.event_id).payload_codec,'event-archive-v1');
  assert.deepEqual((await api('/v1/events?after=0')).body.events.map(originalFromWire),[oldClient,next,third,...more]);
});

test('compact session records stay plain JSON, replay exactly and fence older readers', async t => {
  const {api,d1,stored,tokens}=fixture(t);
  const legacy=event('legacy-session',1,{session:{id:'group',index:0,
    questions:[{id:'first',prompt:'Original question'}],attempts:[]}});
  const compact=event('compact-session',2,{session_encoding:1,session_base:'legacy-session',
    session:{id:'group',stage:'feedback',index:0},session_unset:['draft']});
  const scope={compactSessions:'workspace:space'};
  const enabled={...scope,sessionEncoding:'1'};
  const send=(records,extra={})=>api('/v1/events',
    {method:'POST',body:{events:records},rawWire:true,...extra});
  const capability=async (path,extra)=> (await api(path,extra)).body.capabilities.compact_session_records;
  assert.equal(await capability('/health',{compactSessions:'enabled'}),true);
  assert.equal(await capability('/health',scope),false);
  assert.equal(await capability('/v1/events',enabled),true);
  assert.equal(await capability('/v1/events',{...scope,token:tokens.other}),false);
  assert.equal((await send([compact],{sessionEncoding:'1'})).body.error,'session_encoding_not_enabled');
  assert.equal((await send([compact],scope)).body.error,'session_encoding_update_required');
  assert.equal((await send([{...compact,payload:{...compact.payload,session:{id:[]}}}],enabled)).status,400);
  assert.equal((await send([compact],{...enabled,rawWire:false})).body.error,'invalid_compact_session');
  assert.equal(stored(compact.event_id),undefined);

  assert.equal((await send([legacy],{...enabled,rawWire:false})).status,200);
  const componentCount=()=>d1.db.prepare('SELECT count(*) AS n FROM session_payload_nodes').get().n;
  const before=componentCount();
  assert.equal((await send([compact],enabled)).body.inserted,1);
  assert.equal(stored(compact.event_id).payload_codec,'json');
  assert.equal(stored(compact.event_id).payload_json,canonical(compact.payload));
  assert.equal(componentCount(),before);
  for (const action of ['/v1/maintenance/compact-session','/v1/maintenance/deduplicate-session']) {
    const reply=await api(action,{...enabled,method:'POST',body:{event_id:compact.event_id}});
    assert.equal(reply.body.reason,'compact_session_record');
  }
  const replay={...compact,payload:Object.fromEntries(Object.entries(compact.payload).reverse())};
  assert.equal((await send([replay],enabled)).body.inserted,0);
  const changed={...compact,payload:{...compact.payload,session_unset:['index']}};
  assert.equal((await send([changed],enabled)).status,409);
  assert.equal((await send([{...compact,event_id:'parallel-id'}],enabled)).status,409);

  const carrier=event('compact-backup-import',3,{format:1,events:[compact]},'phone','history_imported');
  assert.equal((await send([carrier],scope)).status,426);
  assert.equal(stored(carrier.event_id),undefined);
  assert.equal((await send([carrier],enabled)).status,200);
  assert.equal((await api('/v1/events',scope)).status,426);
  assert.equal((await api('/v1/events?after=0&through=1',scope)).status,426);
  assert.equal((await api('/v1/restore-points',scope)).status,426);
  assert.equal((await api('/v1/restore-points',enabled)).status,200);
  const page=await api('/v1/events',enabled);
  assert.deepEqual(page.body.events.map(originalFromWire),[legacy,compact,carrier]);
  assert.equal(page.body.cursor,stored(carrier.event_id).seq);
});

test('compact bases must already be from this workspace or precede the child in this upload', async t => {
  const {api,d1,seed,stored}=fixture(t);
  const session={id:'group',stage:'feedback',index:0};
  const compact=(id,sequence,base)=>event(id,sequence,{session_encoding:1,session,
    ...(base?{session_base:base}:{})});
  const send=events=>api('/v1/events',{method:'POST',body:{events},rawWire:true,
    compactSessions:'workspace:space',sessionEncoding:'1'});
  const lookups=()=>d1.queries.filter(sql=>sql.includes('WITH requested(id)')).length;
  const first=compact('first',1);
  const child=compact('child',2,'first');

  const rejected=await send([child,first]);
  assert.equal(rejected.status,409);
  assert.equal(rejected.body.error,'session_base_missing');
  assert.equal(stored('child'),undefined);
  assert.equal(stored('first'),undefined);
  assert.equal(lookups(),1,'several missing dependencies share at most one query');

  assert.equal((await send([first,child])).status,200);
  assert.equal(lookups(),1,'a same-batch ancestor requires no database lookup');
  assert.equal((await send([compact('third',3,'child'),compact('fourth',4,'first')])).status,200);
  assert.equal(lookups(),2,'two unresolved bases share one query');

  seed(event('foreign-session',1,{session},'other'));
  assert.equal((await send([compact('not-foreign',5,'foreign-session')])).body.error,'session_base_missing');
  assert.equal(stored('not-foreign'),undefined);

  const importedBase=event('imported-base',1,{session},'windows');
  const carrier=event('imported-checkpoint',5,{format:1,events:[importedBase]},'phone','history_imported');
  const beforeImport=lookups();
  assert.equal((await send([carrier,compact('after-carrier',6,'imported-base')])).status,200);
  assert.equal(lookups(),beforeImport);
  assert.equal((await send([compact('after-import',7,'imported-base')])).status,200);
  assert.equal(lookups(),beforeImport+1);

  const remaining=compact('orphan',8,'missing-parent');
  const nesting=event('bad-carrier',8,{format:1,events:[remaining]},'phone','history_imported');
  assert.equal((await send([nesting])).body.error,'session_base_missing');
  assert.equal(stored('bad-carrier'),undefined);
});

test('restore listings reuse their event across archive moves and legacy retries', async t => {
  const {api,d1,seed,stored,tokens} = fixture(t);
  const point = {id:'single-point',generation_id:'initial',created_at:stamp,reason:'manual',
    manifest:{event_ranges:[[1,20]],draft:'中文恢复数据。'.repeat(900)}};
  seed(event('source-point',1,{point},'phone','restore_point'));
  const manifest={...point.manifest,created_at:stamp,reason:'manual'};
  const reference={point_id:point.id,generation_id:'initial',source_event_id:'source-point'};
  assert.equal((await api('/v1/restore-points/ref',{method:'POST',body:reference})).status,201);

  const listing=d1.db.prepare('SELECT manifest_json,source_event_seq FROM restore_points').get();
  assert.equal(listing.source_event_seq,stored('source-point').seq);
  assert.ok(Buffer.byteLength(listing.manifest_json)<128);
  const time=Date.parse('2026-11-27T04:02:00.000Z');
  await worker.scheduled({scheduledTime:time},{DB:d1,EVENT_ARCHIVE_WRITES:'enabled'});
  assert.equal(stored('source-point').payload_codec,'event-archive-v1');
  const page=await api('/v1/restore-points');
  assert.equal(page.status,200);
  assert.deepEqual(page.body.points[0].manifest,manifest);
  assert.equal((await api('/v1/restore-points/ref',{method:'POST',body:reference})).status,201);
  seed(event('different-source',2,{point:{...point,reason:'changed'}},'phone','restore_point'));
  assert.equal((await api('/v1/restore-points/ref',{method:'POST',body:{...reference,source_event_id:'different-source'}})).status,409);
  const other=await api('/v1/restore-points/ref',{method:'POST',body:reference,token:tokens.other});
  assert.equal(other.status,409);
  assert.equal(other.body.error,'restore_point_source_missing');
});
