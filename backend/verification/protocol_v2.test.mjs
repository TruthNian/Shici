// Protocol-2 regression: real in-memory SQLite and Worker fetch, no cloud calls.
import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { applyTestMigrations } from './apply_test_migrations.mjs';
import { createHash } from 'node:crypto';
import worker, { PROTOCOL, canonical } from '../worker.js';

const hash=value=>createHash('sha256').update(value).digest('hex');
class D1 {
  constructor() {
    this.db=new DatabaseSync(':memory:'); this.queries=0;
    applyTestMigrations(this.db);
  }
  prepare(sql) {
    const owner=this, statement=this.db.prepare(sql); let values=[];
    return {bind(...args){values=args;return this;},
      async first(){owner.queries++;const row=statement.get(...values)||null;
        if(sql.includes('p.claim_token_sha256')&&owner.pairClaimReadBarrier) await owner.pairClaimReadBarrier();
        return row;},
      async all(){owner.queries++;return {results:statement.all(...values)};},
      async run(){owner.queries++;const row=statement.run(...values);return {meta:{changes:Number(row.changes)}};},
      _run(){owner.queries++;if(statement.columns().length)return {results:statement.all(...values),meta:{changes:0}};
        const row=statement.run(...values);return {meta:{changes:Number(row.changes)}};}
    };
  }
  async batch(statements) {
    this.db.exec('BEGIN');
    try {const result=statements.map(statement=>statement._run());this.db.exec('COMMIT');return result;}
    catch(error){this.db.exec('ROLLBACK');throw error;}
  }
}
function fixture() {
  const d1=new D1();
  for(const id of ['repair-test','other-space']) d1.db.prepare('INSERT INTO workspaces VALUES(?,?,1,?,?)').run(id,'initial','{}','2026-10-12T00:00:00Z');
  const tokens={phone:'1'.repeat(64),windows:'2'.repeat(64),other:'3'.repeat(64)};
  for(const [id,token] of Object.entries(tokens)) d1.db.prepare('INSERT INTO devices(device_id,workspace_id,name,token_sha256,created_at) VALUES(?,?,?,?,?)').run(id,id==='other'?'other-space':'repair-test',id,hash(token),'2026-10-12T00:00:00Z');
  const api=async(path,{method='GET',token=tokens.phone,body,protocol=PROTOCOL}={})=>{
    const response=await worker.fetch(new Request('https://isolated.test'+path,{method,headers:{'x-shici-protocol':String(protocol),...(token?{authorization:'Bearer '+token}:{}),'content-type':'application/json','cf-connecting-ip':'127.0.0.1'},...(body?{body:JSON.stringify(body)}:{})}),{DB:d1});
    return {status:response.status,body:await response.json()};
  };
  return {d1,tokens,api};
}
function event(id,device='phone',sequence=1,payload={sample:true}) {
  return {event_id:id,device_id:device,device_seq:sequence,generation_id:'initial',type:'answer',occurred_at:'2026-10-11T20:00:00.000Z',learning_day:'2026-10-12',payload};
}
function carrier(id,source,sequence=10) {
  return {...event(id,'phone',sequence),type:'history_imported',payload:{format:1,events:source}};
}
const pair=async(api,token)=>{
  const result=await api('/v1/pair',{method:'POST',token,body:{}});
  assert.equal(result.status,201);return result.body;
};

test('current protocol rejects old clients and malformed original payload without saving',async()=>{
  const {api,d1}=fixture();
  for (const protocol of [1,2]) assert.equal((await api('/v1/events',{protocol})).status,426);
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[event('bad','phone',1,[])]}})).status,400);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM events').get().n,0);
});
test('re-pair retains original device/history, replaces only its token',async()=>{
  const {api,tokens,d1}=fixture();
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[event('real')]}})).status,200);
  const code=await pair(api,tokens.windows);
  await api('/v1/devices/phone',{method:'DELETE',token:tokens.windows});
  const claim=await api('/v1/pair/claim',{method:'POST',token:null,body:{code:code.code,name:'re-paired',device_id:'phone'}});
  assert.equal(claim.status,201);assert.equal(claim.body.device_id,'phone');
  assert.equal((await api('/v1/events',{token:tokens.phone})).status,401);
  assert.equal((await api('/v1/events',{token:claim.body.token})).status,200);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM events').get().n,1);
});
test('revoking a device invalidates its unused pairing grants',async()=>{
  const {api,tokens,d1}=fixture();const code=await pair(api,tokens.phone);
  await api('/v1/devices/phone',{method:'DELETE',token:tokens.windows});
  assert.equal((await api('/v1/pair/claim',{method:'POST',token:null,body:{code:code.code,device_id:'new'}})).status,404);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM devices').get().n,3);
});
test('concurrent claims rotate the existing identity only once',async()=>{
  const {api,tokens,d1}=fixture();const code=await pair(api,tokens.windows);
  // Both requests must observe the unused grant before either transaction.
  // Promise.all alone does not guarantee that race after token hashing awaits.
  let reads=0, release;
  const barrier=new Promise(resolve=>{release=resolve;});
  d1.pairClaimReadBarrier=async()=>{if(++reads===2)release();await barrier;};
  const claims=await Promise.all([1,2].map(()=>api('/v1/pair/claim',{method:'POST',token:null,body:{code:code.code,device_id:'phone'}})));
  assert.deepEqual(claims.map(r=>r.status).sort(),[201,409]);
  d1.pairClaimReadBarrier=null;
  const winner=claims.find(result=>result.status===201);
  assert.equal((await api('/v1/events',{token:winner.body.token})).status,200);
  assert.equal((await api('/v1/events',{token:tokens.phone})).status,401);
  assert.equal((await api('/v1/pair/claim',{method:'POST',token:null,body:{code:code.code,device_id:'phone'}})).status,404);
});
test('atomic grant insertion enforces three active codes during a race',async()=>{
  const {api,tokens}=fixture();await pair(api,tokens.phone);await pair(api,tokens.phone);
  const attempts=await Promise.all([1,2].map(()=>api('/v1/pair',{method:'POST',token:tokens.phone,body:{}})));
  assert.deepEqual(attempts.map(r=>r.status).sort(),[201,429]);
});
test('an authorized grant cannot claim an identity in another space',async()=>{
  const {api,tokens}=fixture();const code=await pair(api,tokens.phone);
  assert.equal((await api('/v1/pair/claim',{method:'POST',token:null,body:{code:code.code,device_id:'other'}})).status,409);
});
test('offline original identity/time survives a carrier and cloud manifest',async()=>{
  const {api,tokens,d1}=fixture();const original=event('offline-answer','offline-original',7,{sample:'immutable'});
  const wire=carrier('import-1',[original]);
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[wire]}})).status,200);
  const download=await api('/v1/events',{token:tokens.windows});
  assert.deepEqual(download.body.events[0].payload.events[0],original);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM devices WHERE device_id=?').get('offline-original').n,0);
  const manifest={format:2,event_count:1,event_ranges:[{device_id:'offline-original',from:7,to:7}],extra_event_ids:[],content_version:'test'};
  const point={id:'restorable',generation_id:'initial',reason:'manual',
    created_at:'2026-10-11T20:00:00.000Z',manifest};
  const source={...event('restore-source','phone',11,{point}),type:'restore_point'};
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[source]}})).status,200);
  assert.equal((await api('/v1/restore-points/ref',{method:'POST',body:{point_id:point.id,
    generation_id:point.generation_id,source_event_id:source.event_id}})).status,201);
  assert.equal((await api('/v1/restore-points',{token:tokens.windows})).body.points[0].manifest.event_ranges[0].device_id,'offline-original');
});
test('conflicting imports roll back every outer event in their upload',async()=>{
  const {api,d1}=fixture();const original=event('original','offline',1);
  await api('/v1/events',{method:'POST',body:{events:[carrier('import-a',[original],1)]}});
  const altered={...original,payload:{sample:'different'}};
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[event('good','phone',2),carrier('bad-import',[altered],3)]}})).status,409);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM events').get().n,1);
});
test('later true-device delivery must match an imported immutable original',async()=>{
  const {api,tokens}=fixture();const original=event('old-original','windows',1);
  await api('/v1/events',{method:'POST',body:{events:[carrier('import-a',[original],1)]}});
  assert.equal((await api('/v1/events',{method:'POST',token:tokens.windows,body:{events:[original]}})).status,200);
  assert.equal((await api('/v1/events',{method:'POST',token:tokens.windows,body:{events:[{...original,payload:{changed:true}}]}})).status,409);
});
test('legacy rows without fingerprints still reject an altered import',async()=>{
  const {api,d1}=fixture();const original=event('legacy','windows',1);
  d1.db.prepare('INSERT INTO events(workspace_id,event_id,device_id,device_seq,generation_id,type,occurred_at,learning_day,payload_json,received_at) VALUES(?,?,?,?,?,?,?,?,?,?)')
    .run('repair-test',original.event_id,original.device_id,1,'initial','answer',original.occurred_at,original.learning_day,canonical(original.payload),original.occurred_at);
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[carrier('import-legacy',[{...original,payload:{altered:true}}])]}})).status,409);
});
test('nested carriers and re-used original sequence with another ID are rejected',async()=>{
  const {api}=fixture();
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[carrier('nested',[carrier('old-carrier',[event('a','offline',1)])])]}})).status,400);
  const originals=[event('a','offline',1),event('b','offline',1)];
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[carrier('seq-conflict',originals)]}})).status,409);
});
test('fifty carriers use bulk SQL within the Free invocation query budget',async()=>{
  const {api,d1}=fixture();const events=Array.from({length:50},(_,i)=>carrier('carrier-'+i,[event('original-'+i,'offline',i+1)],i+1));
  d1.queries=0;
  assert.equal((await api('/v1/events',{method:'POST',body:{events}})).status,200);
  assert.ok(d1.queries<10);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM imported_events').get().n,50);
});
test('ordinary live same-ID mismatch rolls back the batch; exact retry acknowledges',async()=>{
  const {api,d1}=fixture();const original=event('same-live','phone',1);
  const first=await api('/v1/events',{method:'POST',body:{events:[original]}});
  assert.equal(first.status,200);
  const retry=await api('/v1/events',{method:'POST',body:{events:[original]}});
  assert.equal(retry.status,200);assert.equal(retry.body.inserted,0);assert.deepEqual(retry.body.event_ids,['same-live']);
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[event('new-in-batch','phone',2),{...original,payload:{changed:true}}]}})).status,409);
  assert.equal(d1.db.prepare('SELECT COUNT(*) n FROM events').get().n,1);
  d1.db.prepare('UPDATE events SET event_sha256=NULL').run();
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[{...original,payload:{legacy_changed:true}}]}})).status,409);
  assert.equal((await api('/v1/events',{method:'POST',body:{events:[original]}})).status,200);

  // Actual Windows 1.0.4 upgrade shape: 8,719 reference changes, 408 question
  // changes, one affected answer. Keep this already-created wire record intact.
  const legacyRevision={...event('legacy-large-revision','phone',2),type:'content_revision',payload:{
    affected_event_ids:['previous-answer'],content_version:'13-test-bundle',
    changed_sense_ids:Array.from({length:8719},(_,i)=>'w-lookup-ref-'+i.toString(16).padStart(12,'0')),
    changed_question_ids:Array.from({length:408},(_,i)=>'w-target-core-recall-'+i)
  }};
  const payloadBytes=Buffer.byteLength(canonical(legacyRevision.payload));
  assert.ok(payloadBytes>128*1024&&payloadBytes<512*1024);
  const accepted=await api('/v1/events',{method:'POST',body:{events:[legacyRevision]}});
  assert.equal(accepted.status,200);assert.deepEqual(accepted.body.event_ids,[legacyRevision.event_id]);
  const stored=d1.db.prepare('SELECT payload_json,event_sha256 FROM events WHERE event_id=?').get(legacyRevision.event_id);
  assert.equal(stored.payload_json,canonical(legacyRevision.payload));
  assert.equal(stored.event_sha256,hash(canonical(legacyRevision)));
  const repeated=await api('/v1/events',{method:'POST',body:{events:[legacyRevision]}});
  assert.equal(repeated.status,200);assert.equal(repeated.body.inserted,0);
  const prefix=(await api('/v1/events')).body;
  const received=prefix.events.find(row=>row.event_id===legacyRevision.event_id)
    ??(await api('/v1/events?after='+prefix.cursor)).body.events.find(row=>row.event_id===legacyRevision.event_id);
  const {seq,...downloaded}=received;assert.ok(seq>0);assert.deepEqual(downloaded,legacyRevision);
  const ordinary=await api('/v1/events',{method:'POST',body:{events:[event('ordinary-large','phone',3,legacyRevision.payload)]}});
  assert.equal(ordinary.status,413);assert.equal(ordinary.body.error,'event_too_large');

  const {api:importApi,tokens:importTokens,d1:importD1}=fixture();
  const largeCarrier={...carrier('large-revision-carrier',[legacyRevision],1),device_id:'windows'};
  assert.equal((await importApi('/v1/events',{method:'POST',token:importTokens.windows,body:{events:[largeCarrier]}})).status,200);
  const imported=(await importApi('/v1/events')).body.events[0];
  assert.deepEqual(imported.payload.events,[legacyRevision]);
  assert.equal(importD1.db.prepare('SELECT event_sha256 FROM imported_events WHERE event_id=?').get(legacyRevision.event_id).event_sha256,hash(canonical(legacyRevision)));
  const normalCarrier={...carrier('large-answer-carrier',[event('large-answer','offline',1,legacyRevision.payload)],2),device_id:'windows'};
  assert.equal((await importApi('/v1/events',{method:'POST',token:importTokens.windows,body:{events:[normalCarrier]}})).status,413);
  const mixedCarrier={...carrier('mixed-large-carrier',[legacyRevision,event('another','offline',1)],2),device_id:'windows'};
  assert.equal((await importApi('/v1/events',{method:'POST',token:importTokens.windows,body:{events:[mixedCarrier]}})).status,413);
});

// Initial device catch-up uses larger read pages while old clients and uploads
// retain their existing limits. Seed only synthetic rows in this in-memory D1.
function seedHistory(d1, events) {
  const insert=d1.db.prepare(`INSERT INTO events(workspace_id,event_id,device_id,device_seq,generation_id,type,occurred_at,learning_day,payload_json,received_at)
    VALUES(?,?,?,?,?,?,?,?,?,?)`);
  d1.db.exec('BEGIN');
  try {
    for(const event of events) insert.run('repair-test',event.event_id,event.device_id,event.device_seq,event.generation_id,
      event.type,event.occurred_at,event.learning_day,canonical(event.payload),event.occurred_at);
    d1.db.exec('COMMIT');
  } catch(error) {d1.db.exec('ROLLBACK');throw error;}
}

test('initial history reads allow 500, keep default 50 and advance only through sent events',async()=>{
  const {api,d1}=fixture();
  seedHistory(d1,Array.from({length:1050},(_,i)=>event('history-'+i,'phone',i+1)));
  const old=await api('/v1/events');
  assert.equal(old.status,200);assert.equal(old.body.events.length,50);assert.equal(old.body.has_more,true);
  const received=[];let cursor=0;
  for(const expected of [500,500,50]) {
    d1.queries=0;
    const page=await api('/v1/events?after='+cursor+'&limit=500');
    assert.equal(page.status,200);assert.equal(page.body.events.length,expected);
    assert.equal(page.body.cursor,page.body.events.at(-1).seq);
    assert.equal(page.body.has_more,received.length+expected<1050);
    assert.ok(d1.queries<=4); // auth, bounded metadata, selected payloads, workspace.
    for(const row of page.body.events) {assert.ok(row.seq>cursor);cursor=row.seq;received.push(row.event_id);}
  }
  assert.equal(new Set(received).size,1050);
  assert.deepEqual(received,Array.from({length:1050},(_,i)=>'history-'+i));
  const empty=await api('/v1/events?after='+cursor+'&limit=500');
  assert.equal(empty.body.events.length,0);assert.equal(empty.body.cursor,cursor);assert.equal(empty.body.has_more,false);
  for(const limit of ['0','-1','501','1.5','NaN','']) {
    const invalid=await api('/v1/events?limit='+encodeURIComponent(limit));
    assert.equal(invalid.status,400);assert.equal(invalid.body.error,'invalid_limit');
  }
  const oversizedUpload=await api('/v1/events',{method:'POST',body:{events:Array.from({length:51},(_,i)=>event('upload-'+i,'phone',1051+i))}});
  assert.equal(oversizedUpload.status,400);assert.equal(oversizedUpload.body.error,'invalid_batch');
});

test('read pages use UTF8 bytes and fetch only the chosen payload prefix',async()=>{
  const {api,d1}=fixture();
  seedHistory(d1,Array.from({length:9},(_,i)=>event('utf8-'+i,'phone',i+1,{text:'词'.repeat(40000)})));
  const selected=[];
  const prepare=d1.prepare.bind(d1);
  d1.prepare=sql=>{
    const statement=prepare(sql);
    if(sql.includes('AS last_candidate')) {
      const run=statement._run.bind(statement);
      statement._run=()=>{const result=run();selected.push(result.results.length);return result;};
    }
    return statement;
  };
  const received=[];let cursor=0;
  for(let i=0;i<9;i++) {
    const page=await api('/v1/events?limit=500&after='+cursor);
    assert.equal(page.status,200);assert.equal(page.body.events.length,1);assert.equal(page.body.has_more,i<8);
    assert.ok(Buffer.byteLength(JSON.stringify(page.body.events),'utf8')<=196608);
    assert.ok(page.body.cursor>cursor);cursor=page.body.cursor;received.push(...page.body.events);
  }
  assert.deepEqual(selected,Array(9).fill(1));
  assert.deepEqual(received.map(row=>row.event_id),Array.from({length:9},(_,i)=>'utf8-'+i));
});

test('bounded history exposes only its assigned sequences and includes the scoped end', async () => {
  const {api,d1}=fixture();
  seedHistory(d1,Array.from({length:10},(_,i)=>event('bounded-'+i,'phone',i+1)));
  const first=await api('/v1/events?after=2&through=6&limit=2');
  assert.deepEqual(first.body.events.map(e=>e.seq),[3,4]);
  assert.equal(first.body.has_more,true);
  assert.equal(first.body.head_cursor,10);
  const last=await api('/v1/events?after=4&through=6&limit=500');
  assert.deepEqual(last.body.events.map(e=>e.seq),[5,6]);
  assert.equal(last.body.cursor,6);
  assert.equal(last.body.has_more,false);
  const empty=await api('/v1/events?after=6&through=6');
  assert.deepEqual(empty.body.events,[]);
  assert.equal(empty.body.cursor,6);
  assert.equal((await api('/v1/events?after=7&through=6')).status,400);
});
test('one oversized historical event is sent alone and never skipped or traps the cursor',async()=>{
  const {api,d1}=fixture();
  seedHistory(d1,[event('legacy-oversized','phone',1,{text:'x'.repeat(710000)}),event('after-legacy','phone',2)]);
  const first=await api('/v1/events?limit=500');
  assert.equal(first.status,200);assert.equal(first.body.events.length,1);
  assert.equal(first.body.events[0].event_id,'legacy-oversized');
  assert.ok(Buffer.byteLength(JSON.stringify(first.body.events),'utf8')>196608);
  assert.equal(first.body.cursor,first.body.events[0].seq);assert.equal(first.body.has_more,true);
  const second=await api('/v1/events?limit=500&after='+first.body.cursor);
  assert.equal(second.body.events.length,1);assert.equal(second.body.events[0].event_id,'after-legacy');
  assert.equal(second.body.has_more,false);
});
