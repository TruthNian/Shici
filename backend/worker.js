// Personal Shici event transport. No user credentials belong in this source.
import { applySessionDelta, createSessionDelta } from './session_delta_core.mjs';
import { ARCHIVE_CODEC, archiveBindings, archiveEventWindow, eventArchiveReader } from './event_payload_archive.mjs';
import { FRAME_CODEC, SessionFrameError, loadFrameParts } from './session_frame.mjs';

export const PROTOCOL = 3;
const COMPACT_SESSION_ENCODING = '1';
const LIMIT = 50;
const READ_LIMIT = 500;
const READ_EVENTS_BYTES = 196608;
const HISTORY_PAGE_BYTES = 384 * 1024;
const RECOVERY_PAYLOAD_BYTES = 524288;
// Reserve 12 KiB for RestorePoint.toJson's fixed metadata and _append fields,
// and 64 KiB for one original event's wire header inside a history carrier.
const RESTORE_MANIFEST_BYTES = 512000;
const HISTORY_SINGLE_PAYLOAD_BYTES = 589824;
const SESSION_CODEC = 'gzip-base64';
const DAG_CODEC = 'json-dag-v1';
const ANCHOR_CODEC = 'session-anchor-v1';
const SESSION_PAYLOAD_BYTES = 131072;
const MAX_DELTAS_PER_ANCHOR = 11;
const DAG_NODE_ID_DOMAIN = 'shici-session-node-encoding-v2\0';
const DAG_INLINE_BYTES = 160;
const DAG_ARRAY_CHUNK = 8;
const DAG_UPLOAD_BATCH_BYTES = 49152;
// At most 13 breadth-first node queries, leaving room under D1 Free's 50-query
// invocation cap for auth, event paging and conflict checks. Deeper legacy JSON
// retains its original plain/gzip codec rather than creating an unreadable DAG.
const DAG_MAX_DEPTH = 12;
const DAG_MAX_NODES = 8192;
const DAG_BIND_BYTES = 1500000;
const DAG_MAX_STORED_BYTES = 8388608;
const DAG_MAX_EXPANDED_BYTES = 33554432;
const SESSION_COMPRESSION_MIN_BYTES = 2048;
const SESSION_COMPRESSION_SAVINGS_BYTES = 512;
const RECOVERY_EVENT_TYPES = new Set(['content_revision','restore_point','generation_restored']);
const CAPABILITIES = Object.freeze({ recovery_payload_bytes: RECOVERY_PAYLOAD_BYTES,
  history_single_payload_bytes: HISTORY_SINGLE_PAYLOAD_BYTES, restore_manifest_bytes: RESTORE_MANIFEST_BYTES,
  pairing_claim_idempotency: true, restore_point_pagination: true, device_sequence_recovery: true,
  session_payload_codec: SESSION_CODEC, session_compaction: true,
  session_component_codec: DAG_CODEC, session_component_reads: true,
  event_upload_bytes: DAG_UPLOAD_BATCH_BYTES });
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const JSON_HEADERS = Object.freeze({ 'content-type': 'application/json; charset=utf-8',
  'cache-control': 'no-store', 'x-content-type-options': 'nosniff' });
const validId = value => typeof value === 'string' && /^[A-Za-z0-9._:-]{1,128}$/.test(value);
const now = () => new Date().toISOString();
export function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  if (value !== null && typeof value === 'object') {
    return `{${Object.keys(value).sort().map(key => `${JSON.stringify(key)}:${canonical(value[key])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}
function batchCanonicalizer() {
  const arrays=new Map();let cachedCharacters=0;
  function visit(value) {
    if(Array.isArray(value)) {
      // Native stringify is only a request-local memo key. Different property
      // orders miss the cache; they still receive the same canonical result.
      const raw=JSON.stringify(value);
      if(raw.length>=2048&&arrays.has(raw)) return arrays.get(raw);
      const text=`[${value.map(visit).join(',')}]`;
      if(raw.length>=2048&&cachedCharacters+raw.length<=1048576) {
        arrays.set(raw,text);cachedCharacters+=raw.length;
      }
      return text;
    }
    if(value!==null&&typeof value==='object') return `{${Object.keys(value).sort().map(key=>`${JSON.stringify(key)}:${visit(value[key])}`).join(',')}}`;
    return JSON.stringify(value);
  }
  return visit;
}
function reply(body, status = 200,capabilities = {}) {
  return new Response(JSON.stringify({ protocol: PROTOCOL, capabilities: {...CAPABILITIES,...capabilities}, ...body }), { status,
    headers: JSON_HEADERS });
}
async function sha(value) {
  const digest = await crypto.subtle.digest('SHA-256', encoder.encode(value));
  return [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2,'0')).join('');
}
function randomToken(bytes = 32) {
  return [...crypto.getRandomValues(new Uint8Array(bytes))].map(byte => byte.toString(16).padStart(2,'0')).join('');
}
async function json(request,includeBytes=false) {
  if (Number(request.headers.get('content-length') || 0) > 1048576) throw new ApiError(413,'body_too_large');
  const body = await request.arrayBuffer();
  const bytes = body.byteLength;
  if (bytes > 1048576) throw new ApiError(413,'body_too_large');
  let value;
  try { value = JSON.parse(decoder.decode(body)); } catch { throw new ApiError(400,'invalid_json'); }
  if (!value || Array.isArray(value) || typeof value !== 'object') throw new ApiError(400,'invalid_json');
  return includeBytes?{body:value,bytes}:value;
}
class ApiError extends Error {
  constructor(status, code) { super(code); this.status = status; this.code = code; }
}
function pathId(value,code) {
  let id;
  try { id=decodeURIComponent(value); } catch { throw new ApiError(400,code); }
  if(!validId(id)) throw new ApiError(400,code);
  return id;
}
async function tokenDigest(request) {
  const header = request.headers.get('authorization') || '';
  if (!header.startsWith('Bearer ')) throw new ApiError(401,'unauthorized');
  const token = header.slice(7);
  if (token.length < 32 || token.length > 256) throw new ApiError(401,'unauthorized');
  return sha(token);
}
async function auth(request, db) {
  const device = await db.prepare('SELECT device_id,workspace_id,name FROM devices WHERE token_sha256=? AND enabled=1')
    .bind(await tokenDigest(request)).first();
  if (!device) throw new ApiError(401,'unauthorized');
  return device;
}
async function workspace(db, device) {
  const row = await db.prepare('SELECT workspace_id,generation_id,revision,config_json,updated_at FROM workspaces WHERE workspace_id=?')
    .bind(device.workspace_id).first();
  return workspaceState(row);
}
function workspaceState(row) {
  return { workspace_id: row.workspace_id, generation_id: row.generation_id, revision: row.revision,
    config: JSON.parse(row.config_json), updated_at: row.updated_at };
}
async function deviceState(db,device) {
  // Imported originals also reserve their origin identity's sequence numbers.
  // Read both maxima in one statement; another workspace's imports do not
  // affect this authenticated identity's local sequence recovery.
  const state=await db.prepare(`SELECT MAX(
    COALESCE((SELECT MAX(device_seq) FROM events WHERE workspace_id=? AND device_id=?),0),
    COALESCE((SELECT MAX(device_seq) FROM imported_events WHERE workspace_id=? AND device_id=?),0)
    ) AS device_seq`).bind(device.workspace_id,device.device_id,device.workspace_id,device.device_id).first();
  return reply({device_id:device.device_id,device_seq:state.device_seq,workspace:await workspace(db,device)});
}
function checkedEvent(event) {
  if (!event || !validId(event.event_id) || !validId(event.device_id) || !validId(event.generation_id) || !validId(event.type)
    || !Number.isSafeInteger(event.device_seq) || event.device_seq<1
    || typeof event.occurred_at!=='string' || !Number.isFinite(Date.parse(event.occurred_at))
    || !/^\d{4}-\d{2}-\d{2}$/.test(event.learning_day || '')
    || !event.payload || typeof event.payload!=='object' || Array.isArray(event.payload)) throw new ApiError(400,'invalid_event');
  return {event_id:event.event_id,device_id:event.device_id,device_seq:event.device_seq,generation_id:event.generation_id,
    type:event.type,occurred_at:event.occurred_at,learning_day:event.learning_day,payload:event.payload};
}
async function compressPayload(bytes,minimumSavings=SESSION_COMPRESSION_SAVINGS_BYTES) {
  const stream = new Blob([bytes]).stream().pipeThrough(new CompressionStream('gzip'));
  const compressed = new Uint8Array(await new Response(stream).arrayBuffer());
  let binary = '';
  for (let i = 0; i < compressed.length; i += 8192) {
    binary += String.fromCharCode(...compressed.subarray(i, i + 8192));
  }
  const stored = JSON.stringify(btoa(binary));
  if (stored.length + minimumSavings > bytes.length) return null;
  return stored;
}
// This codec changes physical storage only. Every node is identified by its
// immutable encoding content, not by a session/content id. Typed encodings keep
// user objects such as {"$ref":...} entirely separate from storage references.
function dagPlan() {
  const memo = new Map(), nodes = new Map(),heights=new Map(),costs=new Map();
  let storedBytes = 0;
  async function encode(value, depth = 0,knownText) {
    if (depth > DAG_MAX_DEPTH) throw new ApiError(400,'event_too_deep');
    const text = knownText??canonical(value), bytes = encoder.encode(text).length;
    if (bytes < DAG_INLINE_BYTES) return ['v',value];
    if (memo.has(text)) {
      const cached=memo.get(text);
      if(depth+cached.height>DAG_MAX_DEPTH) throw new ApiError(400,'event_too_deep');
      return cached.encoded;
    }
    let encoded;
    if (Array.isArray(value)) {
      if (value.length > DAG_ARRAY_CHUNK) {
        const parts=canonicalParts(text);
        // Complete prefix chunks remain identical as attempts are appended.
        // A bounded fanout avoids a flat, ever-growing list of references.
        let span = DAG_ARRAY_CHUNK;
        while (Math.ceil(value.length / span) > DAG_ARRAY_CHUNK) span *= DAG_ARRAY_CHUNK;
        const children = [];
        for (let offset=0; offset<value.length; offset+=span) {
          children.push(await encode(value.slice(offset,offset+span),depth+1,
            `[${parts.slice(offset,offset+span).map(part=>part.text).join(',')}]`));
        }
        encoded = ['c',children];
      } else {
        // A small array is one immutable literal block. Question fields and
        // answer alternatives are not independent storage nodes: splitting
        // them adds recursive work but no useful sharing beyond this block.
        const historyEvents=value.length>0&&value.every(item=>item&&typeof item==='object'&&!Array.isArray(item)
          &&typeof item.event_id==='string'&&typeof item.type==='string'&&item.payload&&typeof item.payload==='object');
        if(historyEvents) {
          // A history carrier contains complete original events, not a quiz
          // leaf. Descend through it so its questions reuse the live nodes.
          const parts=canonicalParts(text),children=[];
          for(let i=0;i<value.length;i++) children.push(await encode(value[i],depth+1,parts[i].text));
          encoded=['a',children];
        } else encoded = ['v',value];
      }
    } else if (value !== null && typeof value === 'object') {
      const parts=canonicalParts(text),keys=parts.map(part=>part.key),children=[];
      for (const part of parts) {
        // Avoid an async call/promise for each tiny scalar, flag and list in
        // every changing session manifest. The same inline threshold applies.
        children.push(encoder.encode(part.text).length<DAG_INLINE_BYTES
          ?['v',value[part.key]]:await encode(value[part.key],depth+1,part.text));
      }
      // Repeated session/question field names are a shared schema component,
      // not another 30-key dictionary copied into every changing snapshot.
      encoded = ['o',[await encode(keys,depth+1),children]];
    } else {
      encoded = ['v',value];
    }
    const height=dagHeight(encoded,heights);
    if(depth+height>DAG_MAX_DEPTH) throw new ApiError(400,'event_too_deep');
    if(encoded[0]==='o') {
      // Session/root objects change on nearly every save. Their full canonical
      // bytes are already protected by the original event hash. Keep these
      // manifests inline; their immutable arrays/strings still use shared nodes.
      memo.set(text,{encoded,height});
      return encoded;
    }
    const node_json = JSON.stringify(encoded);
    // Legacy nodes used SHA(original canonical JSON). The same logical array
    // can now contain inline objects instead of references, so it has a new
    // immutable physical encoding. Address that encoding in a separate domain;
    // keep every legacy node and the strict collision trigger unchanged.
    const id = await sha(DAG_NODE_ID_DOMAIN+node_json);
    const cost=dagCost(encoded,costs);
    cost.nodes++;cost.bytes+=encoder.encode(node_json).length;
    if(cost.nodes>DAG_MAX_NODES||cost.bytes>DAG_MAX_STORED_BYTES) throw new ApiError(413,'event_structure_too_large');
    const reference = ['r',id];
    storedBytes += encoder.encode(node_json).length;
    if (nodes.size >= DAG_MAX_NODES || storedBytes > DAG_MAX_STORED_BYTES) throw new ApiError(413,'event_structure_too_large');
    nodes.set(id,{node_sha256:id,node_json,canonical_bytes:bytes});
    heights.set(id,height);
    costs.set(id,cost);
    memo.set(text,{encoded:reference,height});
    return reference;
  }
  return { encode, nodes, cost:encoded=>dagCost(encoded,costs),
    checkpoint:()=>[nodes.size,memo.size,storedBytes], rollback([nodeCount,memoCount,bytes]) {
    for (const key of [...nodes.keys()].slice(nodeCount)) { nodes.delete(key);heights.delete(key);costs.delete(key); }
    for (const key of [...memo.keys()].slice(memoCount)) memo.delete(key);
    storedBytes=bytes;
  } };
}
// Split already-canonical JSON without serializing the entire question list
// again at every ancestor. Memo hits can skip a shared subtree completely.
function canonicalParts(text) {
  function stringEnd(start) {
    let end=start+1;
    while(true) {
      end=text.indexOf('"',end);
      if(end<0) throw new Error('invalid_canonical_json');
      let slashes=0;for(let i=end-1;text[i]==='\\';i--) slashes++;
      if(slashes%2===0) return end+1;
      end++;
    }
  }
  function valueEnd(start) {
    if(text[start]==='"') return stringEnd(start);
    if(text[start]==='['||text[start]==='{') {
      let depth=1;
      for(let i=start+1;i<text.length;i++) {
        const c=text[i];
        if(c==='"') {i=stringEnd(i)-1;continue;}
        if(c==='['||c==='{') depth++;
        if((c===']'||c==='}')&&--depth===0) return i+1;
      }
      throw new Error('invalid_canonical_json');
    }
    let end=start;while(end<text.length&&text[end]!==','&&text[end]!==']'&&text[end]!=='}') end++;
    return end;
  }
  const parts=[],object=text[0]==='{';
  let offset=1;
  while(offset<text.length-1) {
    let key;
    if(object) {const end=stringEnd(offset);key=JSON.parse(text.slice(offset,end));offset=end+1;}
    const end=valueEnd(offset);
    parts.push({key,text:text.slice(offset,end)});offset=end+1;
  }
  return parts;
}
function dagHeight([tag,value],heights) {
  if(tag==='v') return 0;
  if(tag==='r') return heights.get(value);
  const children=tag==='o'?[value[0],...value[1]]:value;
  return 1+children.reduce((height,child)=>Math.max(height,dagHeight(child,heights)),0);
}
function dagCost([tag,value],costs) {
  if(tag==='v') return {nodes:0,bytes:0};
  if(tag==='r') return {...costs.get(value)};
  const children=tag==='o'?[value[0],...value[1]]:value;
  return children.reduce((cost,child)=>{const next=dagCost(child,costs);cost.nodes+=next.nodes;cost.bytes+=next.bytes;return cost;},{nodes:0,bytes:0});
}
function dagInserts(db,workspaceId,nodes,condition = '',bindings = []) {
  const groups=[];
  let group=[],bytes=2;
  for (const node of nodes.values()) {
    const size=encoder.encode(JSON.stringify(node)).length+1;
    if(size>DAG_BIND_BYTES) throw new ApiError(413,'event_structure_too_large');
    if(group.length&&bytes+size>DAG_BIND_BYTES) { groups.push(group);group=[];bytes=2; }
    group.push(node);bytes+=size;
  }
  if(group.length) groups.push(group);
  return groups.map(group=>db.prepare(`INSERT INTO session_payload_nodes(workspace_id,node_sha256,node_json,canonical_bytes)
    SELECT ?,json_extract(value,'$.node_sha256'),json_extract(value,'$.node_json'),json_extract(value,'$.canonical_bytes')
    FROM json_each(?) WHERE true ${condition} ON CONFLICT(workspace_id,node_sha256) DO NOTHING`)
    .bind(workspaceId,JSON.stringify(group),...bindings));
}
function dagReader(db,workspaceId,localNodes = new Map()) {
  const nodes = new Map(), decoded = new Map(),heights=new Map();
  let storedBytes = 0, expandedBytes = 0;
  function references(encoded,pending,depth=0) {
    if (depth > DAG_MAX_DEPTH || !Array.isArray(encoded) || encoded.length !== 2) throw new Error('invalid_component_encoding');
    const [tag,value] = encoded;
    if (tag === 'r') {
      if (typeof value !== 'string' || !/^[a-f0-9]{64}$/.test(value)) throw new Error('invalid_component_reference');
      if (!nodes.has(value)) pending.add(value);
    } else if (tag === 'v') {
      // A literal's contents are user JSON, never another storage encoding.
      if (value === undefined) throw new Error('invalid_component_literal');
    } else if (tag === 'a' || tag === 'c') {
      if (!Array.isArray(value) || value.length > DAG_ARRAY_CHUNK) throw new Error('invalid_component_array');
      for (const child of value) references(child,pending,depth+1);
    } else if (tag === 'o') {
      if (!Array.isArray(value)||value.length!==2||!Array.isArray(value[1])) throw new Error('invalid_component_object');
      references(value[0],pending,depth+1);
      for(const child of value[1]) references(child,pending,depth+1);
    } else throw new Error('invalid_component_tag');
  }
  async function prepare(rows) {
    let pending = new Set();
    for (const row of rows) if (row.payload_codec === DAG_CODEC) {
      if(!Number.isSafeInteger(row.payload_node_count)||row.payload_node_count<1||row.payload_node_count>DAG_MAX_NODES
        ||!Number.isSafeInteger(row.payload_node_bytes)||row.payload_node_bytes<1||row.payload_node_bytes>DAG_MAX_STORED_BYTES) {
        throw new Error('invalid_component_cost');
      }
      references(JSON.parse(row.payload_json),pending);
    }
    for (let depth=0; pending.size; depth++) {
      if (depth > DAG_MAX_DEPTH || pending.size + nodes.size > DAG_MAX_NODES) throw new Error('component_graph_too_large');
      const ids = [...pending];
      const missing = ids.filter(id => !localNodes.has(id));
      const result = missing.length ? await db.prepare(`SELECT node_sha256,node_json,canonical_bytes FROM session_payload_nodes
        WHERE workspace_id=? AND node_sha256 IN (SELECT value FROM json_each(?))`)
        .bind(workspaceId,JSON.stringify(missing)).all() : {results:[]};
      const rows = [...ids.filter(id => localNodes.has(id)).map(id=>localNodes.get(id)),...result.results];
      if (rows.length !== ids.length) throw new Error('missing_payload_component');
      pending = new Set();
      for (const row of rows) {
        if (!Number.isSafeInteger(row.canonical_bytes) || row.canonical_bytes <= 0
          || row.canonical_bytes > HISTORY_SINGLE_PAYLOAD_BYTES) throw new Error('invalid_component_size');
        storedBytes += encoder.encode(row.node_json).length;
        if (storedBytes > DAG_MAX_STORED_BYTES) throw new Error('component_graph_too_large');
        nodes.set(row.node_sha256,{...row,encoded:JSON.parse(row.node_json)});
      }
      for (const row of rows) references(nodes.get(row.node_sha256).encoded,pending);
    }
  }
  async function materialize(encoded,visiting = new Set(),depth=0) {
    if (depth > DAG_MAX_DEPTH) throw new Error('component_graph_too_deep');
    const [tag,value] = encoded;
    if (tag === 'v') return canonical(value);
    if (tag === 'r') {
      if (visiting.has(value)) throw new Error('cyclic_payload_component');
      if (decoded.has(value)) {
        if(depth+heights.get(value)>DAG_MAX_DEPTH) throw new Error('component_graph_too_deep');
        return decoded.get(value);
      }
      const node = nodes.get(value);
      if (!node) throw new Error('missing_payload_component');
      visiting.add(value);
      // A reference is a physical indirection, not another logical JSON level.
      const result = await materialize(node.encoded,visiting,depth);
      visiting.delete(value);
      const height=dagHeight(node.encoded,heights);
      if(depth+height>DAG_MAX_DEPTH) throw new Error('component_graph_too_deep');
      const text = result, bytes = encoder.encode(text).length;
      expandedBytes += bytes;
      if (expandedBytes > DAG_MAX_EXPANDED_BYTES || bytes !== node.canonical_bytes) {
        throw new Error('payload_component_fingerprint_mismatch');
      }
      decoded.set(value,result);
      heights.set(value,height);
      return result;
    }
    if (tag === 'o') {
      const keys=JSON.parse(await materialize(value[0],visiting,depth+1)),children=value[1],pairs=[];
      if(!Array.isArray(keys)||keys.length!==children.length||keys.some((key,index)=>typeof key!=='string'||index&&keys[index-1]>=key)) {
        throw new Error('invalid_component_object');
      }
      for(let i=0;i<keys.length;i++) pairs.push(`${JSON.stringify(keys[i])}:${await materialize(children[i],visiting,depth+1)}`);
      return `{${pairs.join(',')}}`;
    }
    const children = [];
    for (const child of value) children.push(await materialize(child,visiting,depth+1));
    if (tag === 'c') {
      if (children.some(child => child[0]!=='['||child.at(-1)!==']')) throw new Error('invalid_component_chunk');
      return `[${children.filter(child=>child.length>2).map(child=>child.slice(1,-1)).join(',')}]`;
    }
    return `[${children.join(',')}]`;
  }
  return { prepare, async decode(row,rawOnly=false) {
    if (!Number.isSafeInteger(row.payload_bytes) || row.payload_bytes <= 0
      || row.payload_bytes > HISTORY_SINGLE_PAYLOAD_BYTES) throw new Error('invalid_stored_payload_size');
    const text = await materialize(JSON.parse(row.payload_json));
    if (text[0]!=='{'
      || encoder.encode(text).length !== row.payload_bytes
      || typeof row.event_sha256 !== 'string'
      || await eventFingerprint(row,text) !== row.event_sha256) throw new Error('stored_event_fingerprint_mismatch');
    // The original event hash covers the entire expanded canonical payload,
    // including every referenced descendant. A changed node cannot reach wire.
    return {text,...(rawOnly?{}:{payload:JSON.parse(text)})};
  } };
}
async function decodePayload(row,components,rawOnly=false) {
  const {payload_json, payload_codec, payload_bytes} = row;
  if (payload_codec === DAG_CODEC) {
    if (!components) throw new Error('missing_component_decoder');
    return components.decode(row,rawOnly);
  }
  let text = payload_json;
  if (payload_codec === SESSION_CODEC) {
    if (!Number.isSafeInteger(payload_bytes) || payload_bytes <= 0 || payload_bytes > HISTORY_SINGLE_PAYLOAD_BYTES
      || payload_json.length > 4 * Math.ceil(HISTORY_SINGLE_PAYLOAD_BYTES / 3) + 2) {
      throw new Error('invalid_stored_payload_size');
    }
    const base64 = JSON.parse(payload_json);
    if (typeof base64 !== 'string' || base64.length % 4 !== 0 || !/^[A-Za-z0-9+/]+={0,2}$/.test(base64)) {
      throw new Error('invalid_stored_payload_encoding');
    }
    const binary = atob(base64);
    let inputOffset = 0, outputOffset = 0;
    // Feed small chunks so a high-ratio gzip cannot queue its entire output
    // before the reader can enforce the declared size.
    const input = new ReadableStream({
      pull(controller) {
        const chunk = binary.slice(inputOffset, inputOffset + 1024);
        inputOffset += chunk.length;
        const bytes = new Uint8Array(chunk.length);
        for (let i = 0; i < chunk.length; i++) bytes[i] = chunk.charCodeAt(i);
        controller.enqueue(bytes);
        if (inputOffset === binary.length) controller.close();
      },
    });
    const reader = input.pipeThrough(new DecompressionStream('gzip')).getReader();
    const output = new Uint8Array(payload_bytes);
    try {
      while (true) {
        const {value,done} = await reader.read();
        if (done) break;
        if (outputOffset + value.length > output.length) throw new Error('invalid_stored_payload_size');
        output.set(value, outputOffset);
        outputOffset += value.length;
      }
    } finally {
      await reader.cancel().catch(() => {});
      reader.releaseLock();
    }
    if (outputOffset !== output.length) throw new Error('invalid_stored_payload_size');
    text = decoder.decode(output);
  } else if (payload_codec !== 'json') {
    throw new Error('unknown_stored_payload_codec');
  } else if (payload_bytes !== null && encoder.encode(text).length !== payload_bytes) {
    throw new Error('invalid_stored_payload_size');
  }
  const payload = JSON.parse(text);
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) throw new Error('invalid_stored_payload_shape');
  return {text,payload};
}

async function readSessionFramePart(row) {
  if (!row.node_json.startsWith('"')) return row.node_json;
  return (await decodePayload({payload_json:row.node_json,
    payload_codec:SESSION_CODEC,payload_bytes:row.canonical_bytes})).text;
}

async function readSessionFrameRecipe(row) {
  const stored=JSON.parse(row.payload_json);
  if (Array.isArray(stored)) return stored;
  if (typeof stored?.gzip!=='string'||!Number.isSafeInteger(stored.bytes)||
      stored.bytes<=0||stored.bytes>SESSION_PAYLOAD_BYTES) throw new Error('invalid_stored_session_frame');
  return (await decodePayload({payload_json:JSON.stringify(stored.gzip),
    payload_codec:SESSION_CODEC,payload_bytes:stored.bytes})).payload.frame;
}

async function framePartWrites(db,workspace,nodes) {
  if (!nodes.size) return [];
  const result = await db.prepare(`SELECT node_sha256 FROM session_payload_nodes
    WHERE workspace_id=? AND node_sha256 IN (SELECT value FROM json_each(?))`)
    .bind(workspace,JSON.stringify([...nodes.keys()])).all();
  const existing = new Set(result.results.map(row=>row.node_sha256));
  const pending = new Map();
  for (const [id,node] of nodes) {
    if (existing.has(id)) continue;
    const compressed = node.canonical_bytes>1024
      ? await compressPayload(encoder.encode(node.node_json)) : null;
    pending.set(id,compressed===null?node:{...node,node_json:compressed});
  }
  return dagInserts(db,workspace,pending);
}
function storedEvent({event_id,device_id,device_seq,generation_id,type,occurred_at,learning_day}, payload) {
  return {event_id,device_id,device_seq,generation_id,type,occurred_at,learning_day,payload};
}
async function eventFingerprint(event,payloadText) {
  const header=canonical(storedEvent(event,null));
  return sha(header.replace('"payload":null',()=>`"payload":${payloadText}`));
}

function sessionIdentity(payload) {
  const session = payload.session;
  return session && typeof session === 'object' && !Array.isArray(session)
    && Object.hasOwn(session, 'id') && typeof session.id === 'string' && session.id.length
    ? session.id : null;
}

function isFullSession(row) {
  return row?.type === 'session_saved' && row.payload_anchor_seq === null
    && ['json', SESSION_CODEC, DAG_CODEC].includes(row.payload_codec)
    && typeof row.event_sha256 === 'string';
}

async function verifiedSession(row, components) {
  if ((row.payload_bytes !== null && (!Number.isSafeInteger(row.payload_bytes)
      || row.payload_bytes <= 0 || row.payload_bytes > SESSION_PAYLOAD_BYTES))
      || encoder.encode(row.payload_json).length > SESSION_PAYLOAD_BYTES) {
    throw new Error('invalid_stored_session_size');
  }
  const result = await decodePayload(row, components);
  const canonicalText = row.payload_codec === DAG_CODEC ? result.text : canonical(result.payload);
  if (!sessionIdentity(result.payload) || encoder.encode(result.text).length > SESSION_PAYLOAD_BYTES
      || (row.payload_codec !== DAG_CODEC && await eventFingerprint(row, canonicalText) !== row.event_sha256)) {
    throw new Error('invalid_stored_session_fingerprint');
  }
  return {...result, canonicalText};
}

async function decodeAnchoredSession(row, anchor, anchorPayload, rawOnly = false) {
  if (row.type !== 'session_saved' || !isFullSession(anchor) || anchor.seq !== row.payload_anchor_seq
      || anchor.seq >= row.seq || anchor.workspace_id !== row.workspace_id
      || anchor.generation_id !== row.generation_id || typeof row.event_sha256 !== 'string'
      || !Number.isSafeInteger(row.payload_bytes) || row.payload_bytes <= 0
      || row.payload_bytes > SESSION_PAYLOAD_BYTES || encoder.encode(row.payload_json).length > SESSION_PAYLOAD_BYTES) {
    throw new Error('invalid_stored_session_anchor');
  }
  let stored = JSON.parse(row.payload_json);
  if (stored && Object.hasOwn(stored, 'gzip') && Object.hasOwn(stored, 'bytes') && Object.keys(stored).length === 2) {
    if (typeof stored.gzip !== 'string' || !Number.isSafeInteger(stored.bytes)
        || stored.bytes <= 0 || stored.bytes > SESSION_PAYLOAD_BYTES) {
      throw new Error('invalid_stored_session_delta');
    }
    stored = (await decodePayload({payload_json: JSON.stringify(stored.gzip),
      payload_codec: SESSION_CODEC, payload_bytes: stored.bytes})).payload;
  }
  if (!stored || !Object.hasOwn(stored, 'patch') || (Object.keys(stored).length !== 1
      && !(Object.keys(stored).length === 2 && Object.hasOwn(stored, 'canonical_wire') && stored.canonical_wire === true))) {
    throw new Error('invalid_stored_session_delta');
  }
  const {payload, text, bytes} = applySessionDelta(anchorPayload, stored.patch, {maxExpandedBytes: row.payload_bytes});
  if (sessionIdentity(payload) !== sessionIdentity(anchorPayload) || bytes !== row.payload_bytes
      || await eventFingerprint(row, text) !== row.event_sha256) {
    throw new Error('invalid_stored_session_delta');
  }
  return rawOnly ? {text,canonicalWire:stored.canonical_wire === true} : {text,payload};
}

function historicalPayloadReader(db, workspaceId, stores) {
  const components = dagReader(db, workspaceId);
  const archives = eventArchiveReader(db, workspaceId, stores);
  const anchors = new Map(), verifiedAnchors = new Map();
  let sessionParts = null;
  const recipes = new Map();
  return {
    async prepare(rows, prefetchedAnchors) {
      const requested = [...new Set(rows.filter(row => row.payload_codec === ANCHOR_CODEC)
        .map(row => row.payload_anchor_seq))];
      if (requested.length) {
        const stored = prefetchedAnchors ?? (await db.prepare(`SELECT * FROM events WHERE workspace_id=?
          AND seq IN (SELECT value FROM json_each(?))`).bind(workspaceId, JSON.stringify(requested)).all()).results;
        for (const anchor of stored) anchors.set(anchor.seq, anchor);
        if (anchors.size !== requested.length || [...anchors.values()].some(anchor => !isFullSession(anchor))) {
          throw new Error('invalid_stored_session_anchor');
        }
      }
      await components.prepare([...rows, ...anchors.values()]);
      await archives.prepare(rows);
      for (const row of rows) {
        if (row.payload_codec === FRAME_CODEC) recipes.set(row.seq,await readSessionFrameRecipe(row));
        if (row.payload_codec === ARCHIVE_CODEC && row.payload_node_count>0) {
          recipes.set(row.seq,await archives.frame(row));
        }
      }
      if (recipes.size) {
        sessionParts = await loadFrameParts(db,workspaceId,[...recipes.values()],[],undefined,readSessionFramePart);
      }
    },
    async decode(row, rawOnly = false) {
      if (recipes.has(row.seq)) {
        const payload = sessionParts.restore(recipes.get(row.seq));
        // Each immutable part was hashed on first upload. Reading it back
        // needs JSON, not a new canonical encoding and event hash.
        return {text:JSON.stringify(payload),payload};
      }
      if (row.payload_codec === ARCHIVE_CODEC) {
        const text = await archives.wire(row);
        return rawOnly ? {text} : {text,payload:JSON.parse(text)};
      }
      if (row.payload_codec !== ANCHOR_CODEC) return decodePayload(row, components, rawOnly);
      const anchor = anchors.get(row.payload_anchor_seq);
      if (!verifiedAnchors.has(anchor.seq)) verifiedAnchors.set(anchor.seq, await verifiedSession(anchor, components));
      return decodeAnchoredSession(row, anchor, verifiedAnchors.get(anchor.seq).payload, rawOnly);
    },
  };
}

function eventInsert(db, workspaceId, records, timestamp) {
  return db.prepare(`INSERT INTO events(workspace_id,event_id,device_id,device_seq,generation_id,type,occurred_at,
      learning_day,payload_json,received_at,event_sha256,payload_codec,payload_bytes,payload_node_count,payload_node_bytes)
    SELECT ?,json_extract(value,'$.event_id'),json_extract(value,'$.device_id'),json_extract(value,'$.device_seq'),
      json_extract(value,'$.generation_id'),json_extract(value,'$.type'),json_extract(value,'$.occurred_at'),
      json_extract(value,'$.learning_day'),json_extract(value,'$.payload_json'),?,json_extract(value,'$.event_sha256'),
      json_extract(value,'$.payload_codec'),json_extract(value,'$.payload_bytes'),json_extract(value,'$.payload_node_count'),
      json_extract(value,'$.payload_node_bytes') FROM json_each(?) WHERE true
    ORDER BY CAST(json_each.key AS INTEGER) ON CONFLICT(event_id) DO NOTHING`)
    .bind(workspaceId,timestamp,JSON.stringify(records));
}

function compactSessionRecord(event) {
  return event?.type === 'session_saved' && event.payload?.session_encoding === 1;
}

function compactSessionEnabled(env, device) {
  return env.COMPACT_SESSION_RECORDS === 'enabled' ||
    env.COMPACT_SESSION_RECORDS === `workspace:${device.workspace_id}`;
}

function requireCompactSessionClient(request) {
  if (request.headers.get('x-shici-session-encoding') !== COMPACT_SESSION_ENCODING) {
    throw new ApiError(426,'session_encoding_update_required');
  }
}

function checkCompactSession(request, event, compactSessions, framed = false) {
  if (!compactSessionRecord(event)) return;
  if (!compactSessions) throw new ApiError(426,'session_encoding_not_enabled');
  requireCompactSessionClient(request);
  if (framed || !validId(event.payload.session?.id)) {
    throw new ApiError(400,'invalid_compact_session');
  }
}

async function checkSessionBases(db, workspaceId, unresolved) {
  if (unresolved.size === 0) return;
  const {results} = await db.prepare(`WITH requested(id) AS (SELECT value FROM json_each(?))
    SELECT id FROM requested
    WHERE EXISTS(SELECT 1 FROM events
      WHERE workspace_id=? AND event_id=requested.id AND type='session_saved')
      OR EXISTS(SELECT 1 FROM imported_events WHERE workspace_id=? AND event_id=requested.id)`)
    .bind(JSON.stringify([...unresolved]),workspaceId,workspaceId).all();
  if (results.length !== unresolved.size) throw new ApiError(409,'session_base_missing');
}

async function append(request, db, device, componentWrites, compactSessions) {
  const {body,bytes}=await json(request,true);
  if (!Array.isArray(body.events) || body.events.length < 1 || body.events.length > LIMIT) throw new ApiError(400,'invalid_batch');
  if (body.events.length>1 && bytes>DAG_UPLOAD_BATCH_BYTES) {
    throw new ApiError(413,'batch_requires_smaller_upload');
  }
  const frames=[];
  for (const raw of body.events) {
    const framed=Array.isArray(raw?.payload);
    if (raw?.type==='session_saved' && !framed && !compactSessionRecord(raw)) {
      throw new ApiError(400,'session_frame_required');
    }
    if (framed && raw.type!=='session_saved') throw new ApiError(400,'invalid_session_frame');
    if (framed) frames.push(raw.payload);
  }
  let received;
  try {
    received=await loadFrameParts(db,device.workspace_id,frames,body.parts,sha,readSessionFramePart);
  } catch(error) {
    if (!(error instanceof SessionFrameError)) throw error;
    throw new ApiError(error.code==='session_part_missing'?409:400,error.code);
  }
  const unhashed=new Set(frames.length?(await db.prepare(`SELECT e.event_id FROM events e
      JOIN json_each(?) j ON e.event_id=j.value WHERE e.workspace_id=? AND e.event_sha256 IS NULL`)
    .bind(JSON.stringify(body.events.filter(raw=>raw?.type==='session_saved').map(raw=>raw.event_id)),device.workspace_id)
    .all()).results.map(row=>row.event_id):[]);
  const records=[], ids=[], imported=new Map();
  const earlierSessions = new Set(), unresolvedBases = new Set();
  function recordSession(event) {
    if (event.type !== 'session_saved') return;
    if (compactSessionRecord(event) && Object.hasOwn(event.payload,'session_base')) {
      const base = event.payload.session_base;
      if (!validId(base) || base === event.event_id) throw new ApiError(400,'invalid_compact_session');
      if (!earlierSessions.has(base)) unresolvedBases.add(base);
    }
    earlierSessions.add(event.event_id);
  }
  let expandedBytes=0;
  const canonicalPayload=batchCanonicalizer();
  const timestamp=now();
  for (const raw of body.events) {
    let frame = null, expanded = raw;
    if (Array.isArray(raw?.payload)) {
      frame = raw.payload;
      try {
        expanded = {...raw, payload:received.restore(frame)};
      } catch(error) {
        if (!(error instanceof SessionFrameError)) throw error;
        throw new ApiError(400,error.code);
      }
    }
    const event=checkedEvent(expanded);
    if (event.device_id !== device.device_id) throw new ApiError(403,'device_id_mismatch');
    checkCompactSession(request,event,compactSessions,frame!==null);
    recordSession(event);
    const payload = canonicalPayload(event.payload);
    // Existing revisions and recovery captures are immutable. A supported
    // 1,000-task capture is about 320 KiB with generated-length IDs, so retain
    // the same bounded 512 KiB exception without enlarging ordinary events.
    const singleRecoveryImport=event.type==='history_imported'
      && event.payload.format===1 && Array.isArray(event.payload.events)
      && event.payload.events.length===1
      && RECOVERY_EVENT_TYPES.has(checkedEvent(event.payload.events[0]).type);
    const payloadLimit=singleRecoveryImport?HISTORY_SINGLE_PAYLOAD_BYTES:
      RECOVERY_EVENT_TYPES.has(event.type)?RECOVERY_PAYLOAD_BYTES:131072;
    const payload_bytes = encoder.encode(payload).length;
    if (payload_bytes > payloadLimit) throw new ApiError(413,'event_too_large');
    expandedBytes+=payload_bytes;
    if (body.events.length>1 && expandedBytes>196608) {
      throw new ApiError(413,'batch_requires_smaller_upload');
    }
    const record = {...event,payload_json:payload,payload_codec:'json',payload_bytes,event_sha256:await eventFingerprint(event,payload)};
    // SQL consumes payload_json; retaining payload would serialize the same
    // full snapshot twice in the D1 binding and waste the request CPU budget.
    delete record.payload;
    if (frame && !unhashed.has(event.event_id)) {
      record.payload_codec=FRAME_CODEC;
      const serialized=JSON.stringify(frame);
      const wrapped=encoder.encode(JSON.stringify({frame}));
      const compressed=wrapped.length>512&&wrapped.length<=SESSION_PAYLOAD_BYTES
        ? await compressPayload(wrapped,128) : null;
      const packed=compressed===null?null:JSON.stringify({bytes:wrapped.length,gzip:JSON.parse(compressed)});
      record.payload_json=packed!==null&&encoder.encode(packed).length<encoder.encode(serialized).length
        ? packed : serialized;
      record.payload_node_count=1+(frame[2]?.length??0)+(typeof frame[3]==='string'?1:0)+(frame[4]===null?0:1);
    }
    records.push(record);
    if(event.type==='history_imported') {
      if(event.payload.format!==1 || !Array.isArray(event.payload.events) || !event.payload.events.length) throw new ApiError(400,'invalid_history_import');
      for(const source of event.payload.events) {
        const original=checkedEvent(source);
        if(original.type==='history_imported') throw new ApiError(400,'nested_history_import');
        checkCompactSession(request,original,compactSessions);
        recordSession(original);
        const originalLimit=RECOVERY_EVENT_TYPES.has(original.type)?RECOVERY_PAYLOAD_BYTES:131072;
        const originalText=canonicalPayload(original.payload);
        if(encoder.encode(originalText).length>originalLimit) throw new ApiError(413,'event_too_large');
        const fingerprint=await eventFingerprint(original,originalText);
        const previous=imported.get(original.event_id);
        if(previous&&previous.event_sha256!==fingerprint) throw new ApiError(409,'event_conflict');
        imported.set(original.event_id,{...original,event_sha256:fingerprint,carrier_id:event.event_id});
      }
    }
    ids.push(event.event_id);
  }
  await checkSessionBases(db,device.workspace_id,unresolvedBases);
  const components = dagPlan();
  if (componentWrites) {
    for (const record of records) {
      if (record.type!=='history_imported') continue;
      const checkpoint=components.checkpoint();
      try {
        const encoded=await components.encode(JSON.parse(record.payload_json),0,record.payload_json);
        const cost=components.cost(encoded);
        if (cost.nodes>0) {
          record.payload_json=JSON.stringify(encoded);
          record.payload_codec=DAG_CODEC;
          record.payload_node_count=cost.nodes;
          record.payload_node_bytes=cost.bytes;
        }
      } catch(error) {
        if (!(error instanceof ApiError) || !['event_too_deep','event_structure_too_large'].includes(error.code)) throw error;
        components.rollback(checkpoint);
      }
    }
  }
  const statements=[eventInsert(db,device.workspace_id,records,timestamp)];
  if(imported.size) {
    const originals=[...imported.values()];
    // Existing pre-v2 rows have no fingerprint. Compare their complete original
    // wire record once before the transaction; new concurrent rows are checked
    // by SQL triggers using their stored fingerprint.
    const existing=await db.prepare(`SELECT DISTINCT e.event_id,e.device_id,e.device_seq,e.generation_id,e.type,
      e.occurred_at,e.learning_day,e.payload_json,e.payload_codec,e.payload_bytes,e.event_sha256,e.payload_node_count,e.payload_node_bytes
      FROM json_each(?) j JOIN events e ON e.workspace_id=? AND e.event_sha256 IS NULL AND
      (e.event_id=json_extract(j.value,'$.event_id') OR
       (e.device_id=json_extract(j.value,'$.device_id') AND e.device_seq=json_extract(j.value,'$.device_seq')))`)
      .bind(JSON.stringify(originals),device.workspace_id).all();
    const reader = dagReader(db,device.workspace_id);
    await reader.prepare(existing.results);
    for(const row of existing.results) {
      const source=originals.find(event=>event.event_id===row.event_id || event.device_id===row.device_id&&event.device_seq===row.device_seq);
      const {payload} = await decodePayload(row,reader);
      if(source.event_sha256!==await sha(canonical(storedEvent(row,payload)))) throw new ApiError(409,'event_conflict');
    }
    const fingerprints=originals.map(({event_id,device_id,device_seq,event_sha256,carrier_id})=>({event_id,device_id,device_seq,event_sha256,carrier_id}));
    statements.push(db.prepare(`INSERT INTO imported_events(workspace_id,event_id,device_id,device_seq,event_sha256,carrier_id)
      SELECT ?,json_extract(value,'$.event_id'),json_extract(value,'$.device_id'),json_extract(value,'$.device_seq'),
        json_extract(value,'$.event_sha256'),json_extract(value,'$.carrier_id') FROM json_each(?) WHERE true
      ON CONFLICT(workspace_id,event_id) DO NOTHING`).bind(device.workspace_id,JSON.stringify(fingerprints)));
  }
  // The node insert, events and imported-original fingerprints share one
  // transaction. A later conflict cannot strand components from a failed save.
  const supplied = new Map([...received.supplied.values()].map(({value,...part})=>[part.node_sha256,part]));
  const nodeStatements=[
    ...dagInserts(db,device.workspace_id,components.nodes),
    ...await framePartWrites(db,device.workspace_id,supplied),
  ];
  statements.unshift(...nodeStatements);
  try {
    const result = await db.batch(statements);
    return reply({ event_ids: ids, inserted: result[nodeStatements.length].meta.changes || 0 },200,
      {session_structural_deduplication:componentWrites,compact_session_records:compactSessions});
  } catch (error) {
    if (/event_id_conflict|device_seq_conflict|imported_event_conflict/.test(String(error.message))) throw new ApiError(409,'event_conflict');
    throw error;
  }
}
function componentsEnabled(env, device) {
  return env.SESSION_COMPONENT_WRITES === 'enabled' ||
    env.SESSION_COMPONENT_WRITES === `workspace:${device.workspace_id}`;
}

function unsignedCursor(text) {
  const value = Number(text);
  if (!/^\d+$/.test(text) || !Number.isSafeInteger(value)) {
    throw new ApiError(400,'invalid_cursor');
  }
  return value;
}

async function read(request, url, env) {
  const db = env.DB;
  const after = unsignedCursor(url.searchParams.get('after') ?? '0');
  const throughText = url.searchParams.get('through');
  const through = throughText === null ? Number.MAX_SAFE_INTEGER : unsignedCursor(throughText);
  if (through < after) throw new ApiError(400,'invalid_cursor');
  const byteLimit = throughText === null ? READ_EVENTS_BYTES : HISTORY_PAGE_BYTES;
  const limitText = url.searchParams.get('limit');
  const limit = limitText === null ? LIMIT : Number(limitText);
  if (limitText !== null && (!/^[1-9]\d*$/.test(limitText)
    || !Number.isSafeInteger(limit) || limit>READ_LIMIT)) throw new ApiError(400,'invalid_limit');
  const digest = await tokenDigest(request);
  // Identity, workspace, head and selected bodies use one D1 snapshot. A
  // concurrent publication or archival conversion cannot split the result.
  const [identity, history] = await db.batch([
    db.prepare(`SELECT d.device_id,w.workspace_id,w.generation_id,w.revision,w.config_json,w.updated_at,
      coalesce((SELECT MAX(seq) FROM events WHERE workspace_id=w.workspace_id),0) AS head_cursor
      FROM devices d JOIN workspaces w USING(workspace_id)
      WHERE d.token_sha256=? AND d.enabled=1`).bind(digest),
    db.prepare(`WITH recent AS MATERIALIZED (
      SELECT e.seq,e.payload_anchor_seq,
        COALESCE(e.payload_bytes,length(CAST(e.payload_json AS BLOB))) +
          length(CAST(json_object('seq',e.seq,'event_id',e.event_id,'device_id',e.device_id,
            'device_seq',e.device_seq,'generation_id',e.generation_id,'type',e.type,
            'occurred_at',e.occurred_at,'learning_day',e.learning_day) AS BLOB)) + 12 AS event_bytes,
        coalesce(e.payload_node_count,0) AS nodes,coalesce(e.payload_node_bytes,0) AS node_bytes,
        CASE WHEN e.payload_codec IN ('${FRAME_CODEC}','${ARCHIVE_CODEC}')
          THEN coalesce(e.payload_node_count,0) ELSE 0 END AS frame_parts,
        coalesce(a.payload_bytes,length(CAST(a.payload_json AS BLOB)),0) AS anchor_bytes,
        coalesce(a.payload_node_count,0) AS anchor_nodes,coalesce(a.payload_node_bytes,0) AS anchor_node_bytes
      FROM events e LEFT JOIN events a ON a.seq=e.payload_anchor_seq AND a.workspace_id=e.workspace_id
      WHERE e.workspace_id=(SELECT workspace_id FROM devices WHERE token_sha256=? AND enabled=1)
        AND e.seq>? AND e.seq<=? ORDER BY e.seq LIMIT ?
    ), numbered AS (
      SELECT *,row_number() OVER (PARTITION BY payload_anchor_seq ORDER BY seq) AS anchor_rank FROM recent
    ), bounded AS (
      SELECT *,row_number() OVER page AS n,sum(event_bytes) OVER page AS bytes,
        sum(nodes+CASE WHEN anchor_rank=1 THEN anchor_nodes ELSE 0 END) OVER page AS total_nodes,
        sum(node_bytes+CASE WHEN anchor_rank=1 THEN anchor_node_bytes ELSE 0 END) OVER page AS total_node_bytes,
        sum(CASE WHEN anchor_rank=1 THEN anchor_bytes ELSE 0 END) OVER page AS total_anchor_bytes,
        sum(frame_parts) OVER page AS total_frame_parts
      FROM numbered WINDOW page AS (ORDER BY seq ROWS UNBOUNDED PRECEDING)
    )
    SELECT e.*, (SELECT MAX(seq) FROM recent) AS last_candidate,
      CASE WHEN bounded.anchor_rank=1 AND a.seq IS NOT NULL THEN json_object(
        'seq',a.seq,'workspace_id',a.workspace_id,'event_id',a.event_id,'device_id',a.device_id,
        'device_seq',a.device_seq,'generation_id',a.generation_id,'type',a.type,
        'occurred_at',a.occurred_at,'learning_day',a.learning_day,'payload_codec',a.payload_codec,
        'payload_bytes',a.payload_bytes,'event_sha256',a.event_sha256,'payload_anchor_seq',a.payload_anchor_seq,
        'payload_node_count',a.payload_node_count,'payload_node_bytes',a.payload_node_bytes,
        'payload_json',a.payload_json) END AS anchor
    FROM bounded JOIN events e USING(seq)
      LEFT JOIN events a ON a.seq=e.payload_anchor_seq AND a.workspace_id=e.workspace_id
    WHERE n<=? AND (n=1 OR (bytes+2<=? AND total_nodes<=? AND total_node_bytes<=? AND
      total_anchor_bytes<=? AND total_frame_parts<=1024))
    ORDER BY e.seq`).bind(digest,after,through,limit+1,limit,byteLimit,DAG_MAX_NODES,DAG_MAX_STORED_BYTES,byteLimit),
  ]);
  const device = identity.results[0];
  if (!device) throw new ApiError(401,'unauthorized');
  const compactSessions = compactSessionEnabled(env,device);
  if (compactSessions) requireCompactSessionClient(request);
  const rows = history.results;
  const anchors = rows.filter(row=>row.anchor!==null).map(row=>JSON.parse(row.anchor));
  const reader = historicalPayloadReader(db,device.workspace_id,archiveBindings(env));
  await reader.prepare(rows,anchors);
  const eventJson = [];
  let cursor = after;
  let actualBytes = 2;
  for (const row of rows) {
    const wireText = await eventWireText(reader,row);
    const serialized = JSON.stringify({seq:row.seq,...storedEvent(row,null)})
      .replace('"payload":null',()=>`"payload":${wireText}`);
    const bytes = encoder.encode(serialized).length + (eventJson.length ? 1 : 0);
    if (eventJson.length && actualBytes + bytes > byteLimit) break;
    eventJson.push(serialized);
    cursor = row.seq;
    actualBytes += bytes;
  }
  const size = history.meta?.size_after;
  const envelope = JSON.stringify({protocol:PROTOCOL,capabilities:{...CAPABILITIES,
    session_structural_deduplication:componentsEnabled(env,device),
    compact_session_records:compactSessions},
    cursor,head_cursor:device.head_cursor,has_more:rows.length>0&&rows[0].last_candidate>cursor,
    workspace:workspaceState(device),
    ...(Number.isSafeInteger(size) && size>=0 ? {storage_bytes:size} : {})});
  return new Response(`${envelope.slice(0,-1)},"events":[${eventJson.join(',')}]}`,
    {headers:{...JSON_HEADERS,'x-shici-event-read':'single'}});
}

async function eventWireText(reader,row) {
  const rawOnly = [DAG_CODEC, ANCHOR_CODEC, ARCHIVE_CODEC, FRAME_CODEC].includes(row.payload_codec);
  const {payload,text,canonicalWire} = await reader.decode(row,rawOnly);
  if (!rawOnly) return JSON.stringify(payload);
  // Plain-derived anchors retain JSON.stringify's integer-key ordering.
  return row.payload_codec === ANCHOR_CODEC && !canonicalWire
    ? JSON.stringify(JSON.parse(text)) : text;
}

async function archiveOldEvents(db, time, stores) {
  return archiveEventWindow(db, async (workspaceId, rows) => {
    const reader = historicalPayloadReader(db,workspaceId);
    await reader.prepare(rows.filter(row=>row.payload_codec!==FRAME_CODEC));
    const bodies = [];
    for (const row of rows) {
      if (row.payload_codec === FRAME_CODEC) {
        bodies.push(await readSessionFrameRecipe(row));
        continue;
      }
      const text = await eventWireText(reader,row);
      // The structural and anchor decoders have already checked this hash.
      if (![DAG_CODEC,ANCHOR_CODEC].includes(row.payload_codec) &&
          await eventFingerprint(row,canonical(JSON.parse(text))) !== row.event_sha256) {
        throw new Error('archive_source_fingerprint_mismatch');
      }
      bodies.push(text);
    }
    return bodies;
  },time,stores);
}

async function hasAnchorDescendants(db, seq) {
  return (await db.prepare('SELECT 1 AS used FROM events WHERE payload_anchor_seq=? LIMIT 1').bind(seq).first()) !== null;
}

async function compactSession(request, db, device) {
  const body = await json(request);
  if (Object.keys(body).length !== 1 || !validId(body.event_id)) throw new ApiError(400,'invalid_compaction_request');
  const load = () => db.prepare('SELECT * FROM events WHERE workspace_id=? AND event_id=?')
    .bind(device.workspace_id,body.event_id).first();
  const before = await load();
  if (!before) throw new ApiError(404,'not_found');
  if (before.type !== 'session_saved') return reply({compacted:false,reason:'not_session'});
  if (before.event_sha256 === null) return reply({compacted:false,reason:'legacy_hash_missing'});
  const reader = historicalPayloadReader(db,device.workspace_id);
  await reader.prepare([before]);
  const original = await reader.decode(before);
  if (compactSessionRecord({...before,payload:original.payload})) return reply({compacted:false,reason:'compact_session_record'});
  if (await sha(canonical(storedEvent(before,original.payload))) !== before.event_sha256) {
    throw new Error('stored_event_fingerprint_mismatch');
  }
  if ([SESSION_CODEC, DAG_CODEC, ANCHOR_CODEC, ARCHIVE_CODEC, FRAME_CODEC].includes(before.payload_codec)) return reply({compacted:false,reason:'already_compacted'});
  if (await hasAnchorDescendants(db, before.seq)) return reply({compacted:false,reason:'referenced_full_anchor'});
  const bytes = encoder.encode(original.text);
  if (bytes.length <= SESSION_COMPRESSION_MIN_BYTES) return reply({compacted:false,reason:'too_small'});
  if (bytes.length > HISTORY_SINGLE_PAYLOAD_BYTES) throw new Error('invalid_stored_payload_size');
  const compressed = await compressPayload(bytes);
  if (compressed === null) return reply({compacted:false,reason:'no_savings'});

  const encoded = await decodePayload({payload_json:compressed,payload_codec:SESSION_CODEC,payload_bytes:bytes.length});
  if (encoded.text !== original.text) throw new Error('payload_compression_mismatch');
  const update = await db.prepare(`UPDATE events SET payload_json=?,payload_codec=?,payload_bytes=?
    WHERE workspace_id=? AND event_id=? AND seq=? AND device_id=? AND device_seq=? AND generation_id=? AND type=?
    AND occurred_at=? AND learning_day=? AND received_at=? AND event_sha256=?
    AND payload_codec='json' AND payload_bytes IS ? AND payload_json=?
    AND NOT EXISTS(SELECT 1 FROM events dependent WHERE dependent.payload_anchor_seq=events.seq)`)
    .bind(compressed,SESSION_CODEC,bytes.length,before.workspace_id,before.event_id,before.seq,
      before.device_id,before.device_seq,before.generation_id,before.type,before.occurred_at,before.learning_day,
      before.received_at,before.event_sha256,before.payload_bytes,before.payload_json).run();
  const after = await load();
  const changes = update.meta.changes;
  if (changes === 0 && after?.payload_codec !== SESSION_CODEC) throw new ApiError(409,'event_conflict');
  if (!after || after.payload_codec !== SESSION_CODEC || after.seq !== before.seq
    || after.workspace_id !== before.workspace_id || after.received_at !== before.received_at
    || after.event_sha256 !== before.event_sha256 || (changes !== 0 && changes !== 1)
    || (changes === 1 && after.payload_json !== compressed)) {
    throw new Error('compaction_readback_mismatch');
  }
  const verified = await decodePayload(after);
  if (verified.text !== original.text || await sha(canonical(storedEvent(after,verified.payload))) !== before.event_sha256) {
    throw new Error('compaction_readback_mismatch');
  }
  return changes === 1
    ? reply({compacted:true,before_bytes:bytes.length,after_bytes:after.payload_json.length})
    : reply({compacted:false,reason:'already_compacted'});
}
async function deduplicateSession(request,db,device,componentWrites) {
  const body = await json(request);
  if (Object.keys(body).length !== 1 || !validId(body.event_id)) throw new ApiError(400,'invalid_compaction_request');
  if(!componentWrites) throw new ApiError(409,'component_writes_disabled');
  const load = () => db.prepare('SELECT * FROM events WHERE workspace_id=? AND event_id=?')
    .bind(device.workspace_id,body.event_id).first();
  const before = await load();
  if (!before) throw new ApiError(404,'not_found');
  if (before.type !== 'session_saved' && before.type !== 'history_imported') return reply({compacted:false,reason:'not_session'});
  if (before.event_sha256 === null) return reply({compacted:false,reason:'legacy_hash_missing'});
  const reader = historicalPayloadReader(db,device.workspace_id);
  await reader.prepare([before]);
  const original = await reader.decode(before);
  if (compactSessionRecord({...before,payload:original.payload})) return reply({compacted:false,reason:'compact_session_record'});
  if (await sha(canonical(storedEvent(before,original.payload))) !== before.event_sha256) throw new Error('stored_event_fingerprint_mismatch');
  if (before.payload_codec === DAG_CODEC) return reply({compacted:false,reason:'already_deduplicated'});
  if ([ANCHOR_CODEC, ARCHIVE_CODEC, FRAME_CODEC].includes(before.payload_codec)) return reply({compacted:false,reason:'already_compacted'});
  if (await hasAnchorDescendants(db, before.seq)) return reply({compacted:false,reason:'referenced_full_anchor'});
  // Historical spelling/spacing must round-trip byte for byte. Keep its
  // existing plain/gzip representation if it is not canonical JSON.
  if (canonical(original.payload) !== original.text) return reply({compacted:false,reason:'noncanonical_legacy'});
  const plan = dagPlan();
  let payload;
  try { payload=JSON.stringify(await plan.encode(original.payload)); }
  catch(error) {
    if(error instanceof ApiError&&['event_too_deep','event_structure_too_large'].includes(error.code)) return reply({compacted:false,reason:'unsupported_structure'});
    throw error;
  }
  if(plan.cost(JSON.parse(payload)).nodes===0) return reply({compacted:false,reason:'no_shared_components'});
  const localReader = dagReader(db,device.workspace_id,plan.nodes);
  const cost=plan.cost(JSON.parse(payload));
  const proposed = {...before,payload_json:payload,payload_codec:DAG_CODEC,payload_bytes:encoder.encode(original.text).length,
    payload_node_count:cost.nodes,payload_node_bytes:cost.bytes};
  await localReader.prepare([proposed]);
  if ((await decodePayload(proposed,localReader)).text !== original.text) throw new Error('component_encoding_mismatch');
  const present=plan.nodes.size?(await db.prepare(`SELECT node_sha256 FROM session_payload_nodes
    WHERE workspace_id=? AND node_sha256 IN (SELECT value FROM json_each(?))`)
    .bind(device.workspace_id,JSON.stringify([...plan.nodes.keys()])).all()).results:[];
  const existingNodes=new Set(present.map(row=>row.node_sha256));
  const addedBytes=[...plan.nodes.values()].filter(row=>!existingNodes.has(row.node_sha256))
    .reduce((bytes,row)=>bytes+encoder.encode(row.node_json).length+64+encoder.encode(device.workspace_id).length+48,0);
  const where = `workspace_id=? AND event_id=? AND seq=? AND device_id=? AND device_seq=? AND generation_id=? AND type=?
    AND occurred_at=? AND learning_day=? AND received_at=? AND event_sha256=?
    AND payload_codec=? AND payload_bytes IS ? AND payload_json=? AND payload_node_count IS ? AND payload_node_bytes IS ?
    AND NOT EXISTS(SELECT 1 FROM events dependent WHERE dependent.payload_anchor_seq=events.seq)`;
  const bindings = [before.workspace_id,before.event_id,before.seq,before.device_id,before.device_seq,
    before.generation_id,before.type,before.occurred_at,before.learning_day,before.received_at,
    before.event_sha256,before.payload_codec,before.payload_bytes,before.payload_json,before.payload_node_count,before.payload_node_bytes];
  const statements = [];
  statements.push(...dagInserts(db,device.workspace_id,plan.nodes,
    `AND EXISTS(SELECT 1 FROM events WHERE ${where})`,bindings));
  statements.push(db.prepare(`UPDATE events SET payload_json=?,payload_codec=?,payload_bytes=?,payload_node_count=?,payload_node_bytes=? WHERE ${where}`)
    .bind(payload,DAG_CODEC,encoder.encode(original.text).length,cost.nodes,cost.bytes,...bindings));
  const result = await db.batch(statements);
  const changes = result[result.length-1].meta.changes;
  const after = await load();
  if (changes === 0 && after?.payload_codec !== DAG_CODEC) throw new ApiError(409,'event_conflict');
  if (!after || after.payload_codec !== DAG_CODEC || after.seq !== before.seq
    || after.workspace_id !== before.workspace_id || after.received_at !== before.received_at
    || after.event_sha256 !== before.event_sha256 || (changes !== 0 && changes !== 1)
    || (changes === 1 && after.payload_json !== payload)) throw new Error('compaction_readback_mismatch');
  const verifiedReader = dagReader(db,device.workspace_id);
  await verifiedReader.prepare([after]);
  const verified = await decodePayload(after,verifiedReader);
  if (verified.text !== original.text || await sha(canonical(storedEvent(after,verified.payload))) !== before.event_sha256) {
    throw new Error('compaction_readback_mismatch');
  }
  return reply({compacted:changes===1,reason:changes===0?'already_deduplicated':undefined,
    event_before_bytes:encoder.encode(before.payload_json).length,event_after_bytes:encoder.encode(after.payload_json).length,
    new_component_rows:result.slice(0,-1).reduce((count,row)=>count+(row.meta.changes||0),0),
    new_component_bytes_upper_bound:changes?addedBytes:0,logical_payload_bytes:encoder.encode(original.text).length});
}

const stableEventFields = ['workspace_id','seq','event_id','device_id','device_seq','generation_id','type',
  'occurred_at','learning_day','received_at','event_sha256'];
const sessionCasFields = [...stableEventFields,'payload_json','payload_codec','payload_bytes',
  'payload_node_count','payload_node_bytes','payload_anchor_seq'];
const sessionCas = table => sessionCasFields.map(field => `${table}.${field} IS ?`).join(' AND ');
const sessionBindings = row => sessionCasFields.map(field => row[field]);

async function compactAnchoredSession(request, db, device, enabled) {
  if (!enabled) throw new ApiError(409,'anchor_writes_disabled');
  const body = await json(request);
  if (Object.keys(body).length !== 2 || !validId(body.event_id) || !validId(body.anchor_event_id)
      || body.event_id === body.anchor_event_id) throw new ApiError(400,'invalid_compaction_request');
  const load = id => db.prepare('SELECT * FROM events WHERE workspace_id=? AND event_id=?')
    .bind(device.workspace_id,id).first();
  const [before, anchor] = await Promise.all([load(body.event_id), load(body.anchor_event_id)]);
  if (!before || !anchor) throw new ApiError(404,'not_found');
  if (before.type !== 'session_saved' || !isFullSession(anchor) || anchor.seq >= before.seq
      || anchor.generation_id !== before.generation_id) throw new ApiError(409,'incompatible_session_anchor');
  if (before.event_sha256 === null) return reply({compacted:false,reason:'legacy_hash_missing'});

  if (before.payload_codec === ANCHOR_CODEC) {
    if (before.payload_anchor_seq !== anchor.seq) throw new ApiError(409,'event_conflict');
    const reader = historicalPayloadReader(db, device.workspace_id);
    await reader.prepare([before]);
    await reader.decode(before, true);
    return reply({compacted:false,reason:'already_anchored'});
  }
  if (!isFullSession(before)) throw new ApiError(409,'incompatible_session_anchor');
  if (await hasAnchorDescendants(db, before.seq)) return reply({compacted:false,reason:'referenced_full_anchor'});

  const components = dagReader(db, device.workspace_id);
  await components.prepare([before, anchor]);
  const original = await verifiedSession(before, components);
  const base = await verifiedSession(anchor, components);
  if (original.payload.session_encoding === 1 || base.payload.session_encoding === 1 ||
      sessionIdentity(original.payload) !== sessionIdentity(base.payload)) {
    throw new ApiError(409,'incompatible_session_anchor');
  }
  if (original.canonicalText !== original.text) return reply({compacted:false,reason:'noncanonical_legacy'});

  const patchText = canonical({patch:createSessionDelta(base.payload, original.payload),
    ...(before.payload_codec===DAG_CODEC?{canonical_wire:true}:{})});
  const patchBytes = encoder.encode(patchText);
  if (patchBytes.length > SESSION_PAYLOAD_BYTES) return reply({compacted:false,reason:'delta_too_large'});
  const gzip = patchBytes.length > SESSION_COMPRESSION_MIN_BYTES ? await compressPayload(patchBytes) : null;
  const stored = gzip === null ? patchText : canonical({bytes:patchBytes.length,gzip:JSON.parse(gzip)});
  const beforeBytes = encoder.encode(before.payload_json).length, afterBytes = encoder.encode(stored).length;
  if (afterBytes >= beforeBytes) return reply({compacted:false,reason:'no_savings'});
  const proposed = {...before,payload_json:stored,payload_codec:ANCHOR_CODEC,payload_anchor_seq:anchor.seq,
    payload_bytes:encoder.encode(original.text).length,payload_node_count:null,payload_node_bytes:null};
  if ((await decodeAnchoredSession(proposed, anchor, base.payload, true)).text !== original.text) {
    throw new Error('anchored_session_encoding_mismatch');
  }
  const updated = await db.prepare(`UPDATE events SET payload_json=?,payload_codec=?,payload_anchor_seq=?,payload_bytes=?,
      payload_node_count=NULL,payload_node_bytes=NULL
    WHERE ${sessionCas('events')}
      AND EXISTS(SELECT 1 FROM events a WHERE ${sessionCas('a')})
      AND NOT EXISTS(SELECT 1 FROM events dependent WHERE dependent.payload_anchor_seq=events.seq)
      AND (SELECT COUNT(*) FROM events dependent WHERE dependent.payload_anchor_seq=?)<?`)
    .bind(stored,ANCHOR_CODEC,anchor.seq,proposed.payload_bytes,...sessionBindings(before),...sessionBindings(anchor),
      anchor.seq,MAX_DELTAS_PER_ANCHOR).run();
  const after = await load(body.event_id);
  const changed = updated.meta.changes;
  if (!after || !stableEventFields.every(field => before[field] === after[field])
      || after.payload_codec !== ANCHOR_CODEC || after.payload_anchor_seq !== anchor.seq) {
    if (changed === 0) throw new ApiError(409,'event_conflict');
    throw new Error('anchored_session_readback_mismatch');
  }
  if (![0,1].includes(changed) || (changed === 1 && after.payload_json !== stored)) {
    throw new Error('anchored_session_readback_mismatch');
  }
  const verified = historicalPayloadReader(db, device.workspace_id);
  await verified.prepare([after]);
  if ((await verified.decode(after, true)).text !== original.text) throw new Error('anchored_session_readback_mismatch');
  return changed === 0 ? reply({compacted:false,reason:'already_anchored'})
    : reply({compacted:true,event_before_bytes:beforeBytes,event_after_bytes:afterBytes,
      logical_payload_bytes:proposed.payload_bytes});
}
async function createPair(request,db,device) {
  // Existing authorized devices grant the same personal learning space only.
  await json(request);
  const active = await db.prepare('SELECT COUNT(*) AS n FROM pairings WHERE workspace_id=? AND consumed_by IS NULL AND cancelled=0 AND expires_at>?')
    .bind(device.workspace_id,Date.now()).first();
  if (active.n >= 3) throw new ApiError(429,'too_many_active_codes');
  const code = randomToken(8).toUpperCase();
  const pairing_id = `pair-${randomToken(12)}`, expires_at = Date.now()+10*60*1000;
  const inserted=await db.prepare(`INSERT INTO pairings(pairing_id,workspace_id,code_sha256,created_by,expires_at)
    SELECT ?,?,?,?,? WHERE EXISTS(SELECT 1 FROM devices WHERE device_id=? AND enabled=1)
    AND (SELECT COUNT(*) FROM pairings WHERE workspace_id=? AND consumed_by IS NULL AND cancelled=0 AND expires_at>?)<3`)
    .bind(pairing_id,device.workspace_id,await sha(code),device.device_id,expires_at,device.device_id,device.workspace_id,Date.now()).run();
  if(!inserted.meta.changes) throw new ApiError(429,'too_many_active_codes');
  return reply({ pairing_id, code, expires_at, service:'shici-sync' },201);
}
async function claimPair(request,db) {
  const body = await json(request);
  if (typeof body.code !== 'string' || !/^[A-Fa-f0-9 -]{16,24}$/.test(body.code)) throw new ApiError(400,'invalid_pairing_code');
  const code = body.code.replace(/[ -]/g,'').toUpperCase();
  if (body.device_id !== undefined && !validId(body.device_id)) throw new ApiError(400,'invalid_device');
  const recoverable = body.claim_id !== undefined || body.device_token !== undefined;
  if (recoverable && (!validId(body.claim_id) || !validId(body.device_id)
    || typeof body.device_token !== 'string' || !/^[A-Fa-f0-9]{64}$/.test(body.device_token))) {
    throw new ApiError(400,'invalid_pairing_claim');
  }
  const token = recoverable ? body.device_token : randomToken();
  const token_sha256 = await sha(token);
  const pairing = await db.prepare(`SELECT p.pairing_id,p.workspace_id,p.consumed_by,p.claim_id,p.claim_token_sha256,
      p.cancelled,p.expires_at,d.enabled AS creator_enabled FROM pairings p JOIN devices d ON d.device_id=p.created_by
    WHERE p.code_sha256=?`).bind(await sha(code)).first();
  // A timed-out success remains recoverable after code expiry. This is only a
  // read of the exact completed claim and still-current credential: replaying
  // an old request cannot re-enable a revoked device or rotate a newer token.
  const completedClaim = async () => {
    if (!recoverable || !pairing) return null;
    return db.prepare(`SELECT d.device_id,d.workspace_id,d.name FROM pairings p JOIN devices d ON d.device_id=p.consumed_by
      WHERE p.pairing_id=? AND p.consumed_by=? AND p.claim_id=? AND p.claim_token_sha256=?
        AND d.workspace_id=p.workspace_id AND d.enabled=1 AND d.token_sha256=p.claim_token_sha256`)
      .bind(pairing.pairing_id,body.device_id,body.claim_id,token_sha256).first();
  };
  const claimReply = async device => reply({ device_id:device.device_id,token,name:device.name,
    workspace:await workspace(db,device) },201);
  const completed = await completedClaim();
  if (completed) return claimReply(completed);
  const ip = request.headers.get('cf-connecting-ip') || 'unknown';
  const bucket = `pair:${await sha(ip)}:${Math.floor(Date.now()/60000)}`;
  const row = await db.prepare(`INSERT INTO rate_limits(bucket,count,expires_at) VALUES(?,1,?)
    ON CONFLICT(bucket) DO UPDATE SET count=count+1 RETURNING count`).bind(bucket,Date.now()+120000).first();
  if (row.count > 8) throw new ApiError(429,'pairing_rate_limited');
  if (pairing?.consumed_by && recoverable) throw new ApiError(409,'pairing_unavailable');
  if (!pairing || pairing.consumed_by || pairing.cancelled || pairing.expires_at<=Date.now() || !pairing.creator_enabled) {
    throw new ApiError(404,'pairing_unavailable');
  }
  const device_id = body.device_id || `device-${randomToken(12)}`;
  // The client creates its random identity before offline learning. Pairing
  // grants that identity a credential without rewriting historical events.
  const occupied = await db.prepare('SELECT workspace_id FROM devices WHERE device_id=?').bind(device_id).first();
  if (occupied && occupied.workspace_id!==pairing.workspace_id) throw new ApiError(409,'device_id_occupied');
  const name = String(body.name || '新设备').trim().slice(0,80) || '新设备';
  const timestamp=now();
  let result;
  try { result = await db.batch([
    db.prepare(`INSERT INTO devices(device_id,workspace_id,name,token_sha256,created_at)
      SELECT ?,p.workspace_id,?,?,? FROM pairings p JOIN devices d ON d.device_id=p.created_by
      WHERE p.pairing_id=? AND p.consumed_by IS NULL AND p.cancelled=0 AND p.expires_at>? AND d.enabled=1
      ON CONFLICT(device_id) DO UPDATE SET name=excluded.name,token_sha256=excluded.token_sha256,enabled=1
      WHERE devices.workspace_id=excluded.workspace_id`)
      .bind(device_id,name,token_sha256,timestamp,pairing.pairing_id,Date.now()),
    db.prepare(`UPDATE pairings SET consumed_by=?,claim_id=?,claim_token_sha256=? WHERE pairing_id=? AND consumed_by IS NULL
      AND EXISTS(SELECT 1 FROM devices WHERE device_id=? AND token_sha256=?)`)
      .bind(device_id,recoverable?body.claim_id:null,recoverable?token_sha256:null,pairing.pairing_id,device_id,token_sha256),
    db.prepare('DELETE FROM rate_limits WHERE expires_at<?').bind(Date.now()),
  ]); } catch(error) {
    if (/UNIQUE constraint failed: devices\.device_id/.test(String(error.message))) throw new ApiError(409,'device_id_occupied');
    throw error;
  }
  if (!result[0].meta.changes||!result[1].meta.changes) {
    const winner = await completedClaim();
    if (winner) return claimReply(winner);
    throw new ApiError(409,'pairing_unavailable');
  }
  const device={device_id,workspace_id:pairing.workspace_id};
  return reply({ device_id, token, name, workspace:await workspace(db,device) },201);
}
async function updateWorkspace(request,db,device) {
  const body=await json(request);
  if (!Number.isSafeInteger(body.expected_revision) || body.expected_revision<1 || !validId(body.generation_id)) throw new ApiError(400,'invalid_workspace_update');
  if (body.config !== undefined && (typeof body.config!=='object' || !body.config || Array.isArray(body.config))) throw new ApiError(400,'invalid_config');
  const current=await workspace(db,device);
  const config=canonical(body.config===undefined ? current.config : body.config);
  if(encoder.encode(config).length>32768) throw new ApiError(413,'config_too_large');
  const timestamp=now();
  // Conditional UPDATE is the arbiter; no last-arrival overwrite for restores.
  const result=await db.batch([
    db.prepare(`UPDATE workspaces SET generation_id=?,config_json=?,revision=revision+1,updated_at=?
      WHERE workspace_id=? AND revision=?`).bind(body.generation_id,config,timestamp,device.workspace_id,body.expected_revision),
    db.prepare(`INSERT INTO generations(generation_id,workspace_id,parent_id,point_id,created_by,created_at)
      SELECT ?,?,?,?,?,? WHERE EXISTS(SELECT 1 FROM workspaces WHERE workspace_id=? AND revision=? AND updated_at=?)
      ON CONFLICT(generation_id) DO NOTHING`).bind(body.generation_id,device.workspace_id,current.generation_id,
        body.point_id || null,device.device_id,timestamp,device.workspace_id,body.expected_revision+1,timestamp),
  ]);
  const updated=await workspace(db,device);
  if(!result[0].meta.changes) return reply({error:'workspace_conflict',workspace:updated},409);
  return reply({workspace:updated});
}
// Calendar buckets use UTC creation time for the same deterministic choice on
// every server. A daily point is the newest point of its day/week/month. Points
// of other kinds, and dates that cannot be interpreted, are never auto-pruned.
export function retentionSelection(points) {
  const daily=[], keep=new Set();
  for(const point of points) {
    let manifest=point.manifest;
    if(!manifest) {
      try { manifest=JSON.parse(point.manifest_json); } catch { manifest={}; }
    }
    const millis=Date.parse(manifest.created_at || point.created_at);
    if(manifest.reason!=='daily'||!Number.isFinite(millis)) {
      keep.add(point.point_id);
    } else { daily.push({...point,millis}); }
  }
  daily.sort((a,b)=>b.millis-a.millis || b.point_id.localeCompare(a.point_id));
  const days=new Set(),weeks=new Set(),months=new Set();
  for(const point of daily) {
    const date=new Date(point.millis), day=date.toISOString().slice(0,10);
    const monday=new Date(Date.UTC(date.getUTCFullYear(),date.getUTCMonth(),date.getUTCDate()));
    monday.setUTCDate(monday.getUTCDate()-((monday.getUTCDay()+6)%7));
    const week=monday.toISOString().slice(0,10), month=date.toISOString().slice(0,7);
    let retained=false;
    if(!days.has(day)&&days.size<14) {days.add(day);retained=true;}
    if(!weeks.has(week)&&weeks.size<8) {weeks.add(week);retained=true;}
    if(!months.has(month)&&months.size<6) {months.add(month);retained=true;}
    if(retained)keep.add(point.point_id);
  }
  return {keep:[...keep],remove:daily.filter(p=>!keep.has(p.point_id)).map(p=>p.point_id)};
}
async function pruneDailyPoints(db,device) {
  const rows=await db.prepare('SELECT point_id,manifest_json,created_at FROM restore_points WHERE workspace_id=? AND removed=0')
    .bind(device.workspace_id).all();
  const selection=retentionSelection(rows.results);
  if(selection.remove.length) {
    await db.prepare('UPDATE restore_points SET removed=1 WHERE workspace_id=? AND point_id IN (SELECT value FROM json_each(?)) AND removed=0')
      .bind(device.workspace_id,JSON.stringify(selection.remove)).run();
  }
  return selection.remove.length;
}

function restoreManifest(event,payload,pointId,generationId) {
  const point=payload?.point;
  if (event.type!=='restore_point' || point?.id!==pointId ||
      point.generation_id!==generationId || typeof point.reason!=='string' ||
      typeof point.created_at!=='string' || !Number.isFinite(Date.parse(point.created_at)) ||
      !point.manifest || typeof point.manifest!=='object' || Array.isArray(point.manifest)) {
    return null;
  }
  return {...point.manifest,created_at:point.created_at,reason:point.reason};
}

async function pointManifests(db, workspaceId, listings, stores, loadedEvent) {
  const ids=[...new Set(listings.filter(row=>row.source_event_seq!=null)
    .map(row=>row.source_event_seq))];
  const bodies=new Map();
  if (ids.length) {
    const events=ids.length===1&&loadedEvent?.seq===ids[0]
      ? [loadedEvent] : (await db.prepare(`SELECT * FROM events WHERE workspace_id=?
        AND seq IN (SELECT value FROM json_each(?))`).bind(workspaceId,JSON.stringify(ids)).all()).results;
    const reader=historicalPayloadReader(db,workspaceId,stores);
    await reader.prepare(events);
    for (const event of events) bodies.set(event.seq,
      {event,payload:(await reader.decode(event)).payload});
  }
  return listings.map(row=>{
    if (row.source_event_seq==null) return JSON.parse(row.manifest_json);
    const body=bodies.get(row.source_event_seq);
    const manifest=body&&restoreManifest(body.event,body.payload,row.point_id,row.generation_id);
    if (!manifest) throw new Error('restore_point_source_missing');
    return manifest;
  });
}

async function points(request,url,db,device,stores) {
  if(request.method==='GET') {
    const limitText=url.searchParams.get('limit'), limit=limitText===null?200:Number(limitText);
    if(limitText!==null&&(!/^[1-9]\d*$/.test(limitText)||!Number.isSafeInteger(limit)||limit>200)) throw new ApiError(400,'invalid_limit');
    let after=null;
    if(url.searchParams.has('after')) {
      const cursor=url.searchParams.get('after');
      try {
        if(!cursor||cursor.length>1024||!/^[A-Za-z0-9_-]+$/.test(cursor)) throw new Error();
        after=JSON.parse(atob(cursor.replace(/-/g,'+').replace(/_/g,'/')));
        if(!Array.isArray(after)||after.length!==2||typeof after[0]!=='string'||after[0].length>128
          ||!Number.isFinite(Date.parse(after[0]))||!validId(after[1])) throw new Error();
      } catch { throw new ApiError(400,'invalid_cursor'); }
    }
    // Select a byte-bounded immutable prefix before loading any manifests. A
    // count-only page of 200 recovery captures can otherwise exceed 100 MiB.
    const metadata=await db.prepare(`SELECT point_id,generation_id,created_at,
        coalesce(source_manifest_bytes,length(CAST(manifest_json AS BLOB))) AS manifest_bytes
      FROM restore_points WHERE workspace_id=? AND removed=0
        AND (? IS NULL OR created_at<? OR (created_at=? AND point_id<?))
      ORDER BY created_at DESC,point_id DESC LIMIT ?`)
      .bind(device.workspace_id,after?.[0]??null,after?.[0]??null,after?.[0]??null,after?.[1]??null,limit+1).all();
    const selected=[]; let estimatedBytes=2;
    for(const row of metadata.results.slice(0,limit)) {
      const {manifest_bytes,...fields}=row;
      const bytes=Number(manifest_bytes)+encoder.encode(JSON.stringify(fields)).length+12+(selected.length?1:0);
      if(selected.length&&estimatedBytes+bytes>READ_EVENTS_BYTES) break;
      selected.push(row.point_id); estimatedBytes+=bytes;
    }
    const rows=selected.length?(await db.prepare(`SELECT point_id,generation_id,manifest_json,created_at,source_event_seq FROM restore_points
      WHERE workspace_id=? AND point_id IN (SELECT value FROM json_each(?)) ORDER BY created_at DESC,point_id DESC`)
      .bind(device.workspace_id,JSON.stringify(selected)).all()).results:[];
    const manifests=await pointManifests(db,device.workspace_id,rows,stores);
    const points=rows.map((row,i)=>({point_id:row.point_id,generation_id:row.generation_id,
      manifest:manifests[i],created_at:row.created_at}));
    const has_more=metadata.results.length>points.length, last=points.at(-1);
    const next_cursor=has_more&&last?btoa(JSON.stringify([last.created_at,last.point_id]))
      .replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,''):null;
    return reply({points,has_more,next_cursor});
  }
  const body=await json(request);
  if(!validId(body.point_id)||!validId(body.generation_id)) throw new ApiError(400,'invalid_restore_point');
  if (!validId(body.source_event_id)) throw new ApiError(400,'invalid_restore_point');
  const sourceEvent=await db.prepare("SELECT * FROM events WHERE workspace_id=? AND event_id=? AND type='restore_point'")
    .bind(device.workspace_id,body.source_event_id).first();
  if (!sourceEvent) throw new ApiError(409,'restore_point_source_missing');
  const reader=historicalPayloadReader(db,device.workspace_id,stores);
  await reader.prepare([sourceEvent]);
  const manifestObject=restoreManifest(sourceEvent,(await reader.decode(sourceEvent)).payload,
    body.point_id,body.generation_id);
  if (!manifestObject) throw new ApiError(409,'restore_point_source_missing');
  const manifest=canonical(manifestObject);
  const bytes=encoder.encode(manifest).length;
  if(bytes>RESTORE_MANIFEST_BYTES) throw new ApiError(413,'manifest_too_large');
  const listing=canonical({reason:manifestObject.reason,created_at:manifestObject.created_at});
  // Read the actual winner after insertion, in the same transaction. Comparing
  // parsed canonical JSON also permits old manifests with a different key
  // order without rewriting those immutable rows.
  const stored=await db.batch([
    db.prepare(`INSERT INTO restore_points(point_id,workspace_id,created_by,generation_id,manifest_json,created_at,
        source_event_seq,source_manifest_bytes)
      VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(point_id) DO NOTHING`)
      .bind(body.point_id,device.workspace_id,device.device_id,body.generation_id,listing,now(),sourceEvent.seq,bytes),
    db.prepare('SELECT manifest_json,generation_id,workspace_id,point_id,source_event_seq FROM restore_points WHERE point_id=?').bind(body.point_id),
  ]);
  const winner=stored[1].results[0];
  if(!winner||winner.workspace_id!==device.workspace_id||winner.generation_id!==body.generation_id) {
    throw new ApiError(409,'restore_point_conflict');
  }
  if (sourceEvent.seq!==winner.source_event_seq) {
    const [original]=await pointManifests(db,device.workspace_id,[winner],stores);
    if (canonical(original)!==manifest) throw new ApiError(409,'restore_point_conflict');
    if (winner.source_event_seq===null) {
      // A matching legacy listing can drop its second copy without changing
      // the listing time, identity, or whether the user removed it.
      await db.prepare(`UPDATE restore_points SET manifest_json=?,source_event_seq=?,source_manifest_bytes=?
        WHERE point_id=? AND workspace_id=? AND source_event_seq IS NULL AND manifest_json=?`)
        .bind(listing,sourceEvent.seq,bytes,body.point_id,device.workspace_id,winner.manifest_json).run();
    }
  }
  // Creation has succeeded before old daily listings are hidden. A retry also
  // finishes any interrupted pruning; underlying event history is untouched.
  const pruned=await pruneDailyPoints(db,device);
  return reply({point_id:body.point_id,pruned_daily_points:pruned},201);
}
function diagnosticRoute(method,path) {
  const routes={
    'GET /health':'health', 'POST /v1/events':'events.append', 'GET /v1/events':'events.read',
    'POST /v1/maintenance/compact-session':'maintenance.compact_session',
    'POST /v1/maintenance/deduplicate-session':'maintenance.deduplicate_session',
    'POST /v1/maintenance/anchor-session':'maintenance.anchor_session',
    'GET /v1/workspace':'workspace.read', 'PUT /v1/workspace':'workspace.update',
    'GET /v1/device-state':'device_state.read', 'POST /v1/pair/claim':'pairing.claim',
    'POST /v1/pair':'pairing.create', 'DELETE /v1/pair':'pairing.cancel',
    'GET /v1/devices':'devices.list', 'GET /v1/restore-points':'restore_points.list',
    'POST /v1/restore-points/ref':'restore_points.reference',
  };
  const route=routes[`${method} ${path}`];
  if(route) return route;
  if(method==='DELETE'&&path.startsWith('/v1/devices/')) return 'devices.revoke';
  if(method==='DELETE'&&path.startsWith('/v1/restore-points/')) return 'restore_points.remove';
  return 'unknown';
}
function diagnosticCategory(error) {
  let detail='';
  try { detail=`${error?.code??''} ${error?.message??''}`.slice(0,4096); } catch {}
  // Only these fixed categories leave the process. Never emit the source text,
  // SQL, bindings, request data or exception object used for classification.
  if(/SQLITE_FULL|database or disk is full|maximum (?:DB|database) size|maximum account storage limit|reached (?:your|the) storage limit/i.test(detail)) return 'storage_full';
  if(/no such (?:table|column|function|trigger)|has no column named|ON CONFLICT clause does not match|foreign key mismatch/i.test(detail)) return 'schema_error';
  if(/SQLITE_CONSTRAINT|(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed/i.test(detail)) return 'constraint_error';
  if(/(?:quota|limit).{0,64}(?:exceeded|exhausted)|(?:exceeded|exhausted).{0,64}(?:quota|limit)|too many (?:queries|subrequests|requests)|maximum (?:database size|storage capacity)/i.test(detail)) return 'quota_or_limit';
  return 'unknown';
}
export default { async scheduled(controller,env) {
  if (env.EVENT_ARCHIVE_WRITES !== 'enabled') return;
  try {
    const result = await archiveOldEvents(env.DB,controller.scheduledTime,archiveBindings(env));
    if (result.archived) console.log(JSON.stringify({route:'archive.events',...result}));
  } catch(error) {
    console.error(JSON.stringify({route:'archive.events',category:diagnosticCategory(error)}));
    throw error;
  }
}, async fetch(request,env) {
  let route='unknown';
  try {
    const url=new URL(request.url), path=url.pathname;
    route=diagnosticRoute(request.method,path);
    if(request.method==='GET'&&path==='/health') {
      const row=await env.DB.prepare('SELECT 1 AS ok').first();
      return reply({ok:row.ok===1,service:'shici-sync'},200,
        {session_structural_deduplication:env.SESSION_COMPONENT_WRITES==='enabled',
          session_component_write_scope:env.SESSION_COMPONENT_WRITES==='enabled'?'all':env.SESSION_COMPONENT_WRITES?.startsWith('workspace:')?'workspace':'disabled',
          event_archive_writes:env.EVENT_ARCHIVE_WRITES==='enabled',
          compact_session_records:env.COMPACT_SESSION_RECORDS==='enabled',
          fast_event_reads:true});
    }
    const version=request.headers.get('x-shici-protocol');
    if(version!==String(PROTOCOL)) throw new ApiError(426,'protocol_update_required');
    if(path==='/v1/pair/claim'&&request.method==='POST') return await claimPair(request,env.DB);
    if(path==='/v1/events'&&request.method==='GET') return await read(request,url,env);
    const device=await auth(request,env.DB);
    const componentWrites=componentsEnabled(env,device);
    const compactSessions=compactSessionEnabled(env,device);
    if(path==='/v1/events'&&request.method==='POST') return await append(request,env.DB,device,componentWrites,compactSessions);
    if(path==='/v1/maintenance/compact-session'&&request.method==='POST') return await compactSession(request,env.DB,device);
    if(path==='/v1/maintenance/deduplicate-session'&&request.method==='POST') return await deduplicateSession(request,env.DB,device,componentWrites);
    if(path==='/v1/maintenance/anchor-session'&&request.method==='POST') {
      const anchorWrites = env.SESSION_ANCHOR_WRITES === 'enabled'
        || env.SESSION_ANCHOR_WRITES === `workspace:${device.workspace_id}`;
      return await compactAnchoredSession(request,env.DB,device,anchorWrites);
    }
    if(path==='/v1/device-state'&&request.method==='GET') return await deviceState(env.DB,device);
    if(path==='/v1/workspace'&&request.method==='GET') return reply({workspace:await workspace(env.DB,device)});
    if(path==='/v1/workspace'&&request.method==='PUT') return await updateWorkspace(request,env.DB,device);
    if(path==='/v1/pair'&&request.method==='POST') return await createPair(request,env.DB,device);
    if(path==='/v1/pair'&&request.method==='DELETE') {
      const id=url.searchParams.get('id');
      await env.DB.prepare('UPDATE pairings SET cancelled=1 WHERE pairing_id=? AND workspace_id=?').bind(id,device.workspace_id).run();
      return reply({cancelled:true});
    }
    if(path==='/v1/devices'&&request.method==='GET') {
      const rows=await env.DB.prepare('SELECT device_id,name,enabled,created_at FROM devices WHERE workspace_id=? ORDER BY created_at').bind(device.workspace_id).all();
      return reply({devices:rows.results});
    }
    if(path.startsWith('/v1/devices/')&&request.method==='DELETE') {
      const id=pathId(path.slice('/v1/devices/'.length),'invalid_device');
      await env.DB.batch([
        env.DB.prepare('UPDATE devices SET enabled=0 WHERE device_id=? AND workspace_id=?').bind(id,device.workspace_id),
        env.DB.prepare('UPDATE pairings SET cancelled=1 WHERE created_by=? AND workspace_id=? AND consumed_by IS NULL')
          .bind(id,device.workspace_id),
      ]);
      return reply({revoked:true});
    }
    if(path==='/v1/restore-points'&&request.method==='GET') {
      if (compactSessions) requireCompactSessionClient(request);
      return await points(request,url,env.DB,device,archiveBindings(env));
    }
    if(path==='/v1/restore-points/ref'&&request.method==='POST') return await points(request,url,env.DB,device,archiveBindings(env));
    if(path.startsWith('/v1/restore-points/')&&request.method==='DELETE') {
      const id=pathId(path.slice('/v1/restore-points/'.length),'invalid_restore_point');
      // Retention removes only the listing; historical events remain intact.
      await env.DB.prepare('UPDATE restore_points SET removed=1 WHERE point_id=? AND workspace_id=?').bind(id,device.workspace_id).run();
      return reply({removed:true});
    }
    return reply({error:'not_found'},404);
  } catch(error) {
    if(error instanceof ApiError) return reply({error:error.code},error.status);
    const request_id=crypto.randomUUID();
    const failure_category=diagnosticCategory(error);
    console.error(JSON.stringify({route,category:failure_category,request_id}));
    return reply({error:'service_error',request_id,failure_category},500);
  }
} };
