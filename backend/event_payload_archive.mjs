import { FRAME_CODEC } from './session_frame.mjs';

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const blockLimit = 524288;
const batchLimit = 32;
const sourceLimit = 196608;
const minimumAge = 2 * 86400000;
const archiveStoreLimit = 400000000;
export const ARCHIVE_CODEC = 'event-archive-v1';

function parsePointer(text) {
  const pointer = JSON.parse(text);
  if (typeof pointer !== 'string' ||
      !/^(?:[a-f0-9-]{36}|[1-9]:[a-f0-9]{64})$/.test(pointer)) {
    throw new Error('invalid_event_archive_pointer');
  }
  return pointer;
}
export function archiveBindings(env) {
  const stores = new Map();
  for (let slot = 1; slot <= 9; slot++) {
    const store = env[`ARCHIVE_DB_${slot}`];
    if (store) stores.set(slot, store);
  }
  return stores;
}

function pointerSlot(pointer) {
  return pointer[1] === ':' ? Number(pointer[0]) : 0;
}

async function expand(row) {
  if (!row || !Number.isSafeInteger(row.unpacked_bytes) ||
      row.unpacked_bytes < 1 || row.unpacked_bytes > blockLimit) {
    throw new Error('invalid_event_archive_size');
  }
  const bytes = new Uint8Array(row.unpacked_bytes);
  const input = new Blob([Uint8Array.from(row.compressed)]);
  const reader = input.stream().pipeThrough(new DecompressionStream('gzip')).getReader();
  let offset = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      if (offset + value.length > bytes.length) throw new Error('invalid_event_archive_size');
      bytes.set(value, offset);
      offset += value.length;
    }
  } finally {
    await reader.cancel().catch(() => {});
    reader.releaseLock();
  }
  if (offset !== bytes.length) throw new Error('invalid_event_archive_size');
  return new Map(JSON.parse(decoder.decode(bytes)));
}

export function eventArchiveReader(db, workspace, stores) {
  const blocks = new Map();
  async function storedRecord(row) {
    const id = parsePointer(row.payload_json);
    const block = blocks.get(id);
    if (!(block instanceof Map)) blocks.set(id, await expand(block));
    return blocks.get(id).get(row.seq);
  }
  return {
    async prepare(rows) {
      const ids = [...new Set(rows.filter(row => row.payload_codec === ARCHIVE_CODEC)
        .map(row => parsePointer(row.payload_json)))];
      if (!ids.length) return;
      const bySlot = new Map();
      for (const id of ids) {
        const slot = pointerSlot(id);
        if (!bySlot.has(slot)) bySlot.set(slot, []);
        bySlot.get(slot).push(id);
      }
      for (const [slot, keys] of bySlot) {
        const store = slot === 0 ? db : stores?.get(slot);
        if (!store) throw new Error('event_archive_binding_missing');
        const { results } = await store.prepare(`SELECT archive_id,unpacked_bytes,compressed
          FROM event_payload_archives WHERE workspace_id=? AND archive_id IN (SELECT value FROM json_each(?))`)
          .bind(workspace, JSON.stringify(keys)).all();
        for (const row of results) blocks.set(row.archive_id, row);
      }
      if (blocks.size !== ids.length) throw new Error('event_archive_missing');
    },
    async wire(row) {
      const text = await storedRecord(row);
      if (typeof text !== 'string' || text[0] !== '{' ||
          encoder.encode(text).length !== row.payload_bytes) {
        throw new Error('invalid_event_archive_record');
      }
      return text;
    },
    async frame(row) {
      const frame = await storedRecord(row);
      if (!Array.isArray(frame)) throw new Error('invalid_event_archive_frame');
      return frame;
    },
  };
}

// A scheduled pass walks a bounded primary-key window. Revisit earlier full
// anchors after archived dependants no longer need them.
export async function archiveEventWindow(db, decode, scheduledTime, stores = new Map()) {
  const state = await db.prepare('SELECT seq,sweep_seq FROM event_archive_progress WHERE id=1').first();
  const sweep = state?.seq > 0 && Math.floor(scheduledTime / 60000) % 20 === 0;
  const column = sweep ? 'sweep_seq' : 'seq';
  const after = state?.[column] ?? 0;
  const bound = sweep ? 'AND seq<=?' : '';
  const candidates = (await db.prepare(`SELECT seq,workspace_id,received_at,
      COALESCE(payload_bytes,length(CAST(payload_json AS BLOB))) AS wire_bytes,
      event_sha256 IS NOT NULL AND payload_codec<>? AND
        NOT EXISTS(SELECT 1 FROM events d WHERE d.payload_anchor_seq=e.seq) AS eligible
    FROM events e WHERE seq>? ${bound} ORDER BY seq LIMIT ?`)
    .bind(ARCHIVE_CODEC, after, ...(sweep ? [state.seq] : []), batchLimit).all()).results;
  const cutoff = new Date(scheduledTime - minimumAge).toISOString();
  const window = [];
  let cursor = after;
  let workspace;
  let size = 0;
  for (const candidate of candidates) {
    if (candidate.received_at >= cutoff) break;
    if (candidate.eligible && candidate.wire_bytes <= sourceLimit) {
      if (window.length && (candidate.workspace_id !== workspace ||
          size + candidate.wire_bytes > sourceLimit)) break;
      workspace = candidate.workspace_id;
      window.push(candidate);
      size += candidate.wire_bytes;
    }
    cursor = candidate.seq;
  }
  const advance = next => db.prepare(`INSERT INTO event_archive_progress(id,seq,sweep_seq) VALUES(1,?,?)
    ON CONFLICT(id) DO UPDATE SET ${column}=excluded.${column} WHERE event_archive_progress.${column}=?`)
    .bind(sweep ? 0 : next, sweep ? next : 0, after);
  if (cursor === after) {
    if (sweep && after > 0) await advance(0).run();
    return { archived: 0, savedBytes: 0 };
  }
  if (!window.length) {
    await advance(cursor).run();
    return { archived: 0, savedBytes: 0 };
  }
  const rows = (await db.prepare(`SELECT * FROM events WHERE workspace_id=?
    AND seq IN (SELECT value FROM json_each(?)) AND payload_codec<>?
    AND NOT EXISTS(SELECT 1 FROM events d WHERE d.payload_anchor_seq=events.seq) ORDER BY seq`)
    .bind(workspace, JSON.stringify(window.map(row => row.seq)), ARCHIVE_CODEC).all()).results;
  if (!rows.length) {
    await advance(cursor).run();
    return { archived: 0, savedBytes: 0 };
  }
  const bodies = await decode(workspace, rows);
  const raw = encoder.encode(JSON.stringify(rows.map((row, i) => [row.seq, bodies[i]])));
  if (raw.length > blockLimit) {
    await advance(cursor).run();
    return { archived: 0, savedBytes: 0 };
  }
  const packed = new Uint8Array(await new Response(
    new Blob([raw]).stream().pipeThrough(new CompressionStream('gzip'))).arrayBuffer());
  const before = rows.reduce((sum, row) => sum + encoder.encode(row.payload_json).length, 0);
  const savedBytes = before - packed.length - rows.length * (stores.size ? 68 : 38) - 128;
  if (savedBytes < 128) {
    await advance(cursor).run();
    return { archived: 0, savedBytes: 0 };
  }

  let id = crypto.randomUUID();
  if (stores.size) {
    let destination;
    let slot;
    for (const [candidateSlot, store] of stores) {
      const { meta } = await store.prepare('SELECT 1').all();
      if (Number.isSafeInteger(meta.size_after) && meta.size_after >= archiveStoreLimit) continue;
      destination = store;
      slot = candidateSlot;
      break;
    }
    if (!destination) throw new Error('event_archive_store_capacity');
    const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', raw));
    id = `${slot}:${Array.from(hash, value => value.toString(16).padStart(2, '0')).join('')}`;
    // Commit the content-addressed body first. A retry after a failure between
    // databases reuses it. A pointer is never visible before its durable body.
    await destination.prepare(`INSERT INTO event_payload_archives VALUES(?,?,?,?)
      ON CONFLICT(workspace_id,archive_id) DO NOTHING`)
      .bind(id, workspace, raw.length, packed).run();
  }
  const lengths = JSON.stringify(Object.fromEntries(
    rows.map((row, i) => [row.seq, row.payload_codec===FRAME_CODEC
      ? row.payload_bytes : encoder.encode(bodies[i]).length])));
  const publish = db.prepare(`UPDATE events SET payload_json=?,payload_codec=?,payload_bytes=(SELECT value FROM json_each(?)
        WHERE key=CAST(events.seq AS TEXT)),payload_anchor_seq=NULL,payload_session_id=NULL,
        payload_node_count=CASE WHEN payload_codec=? THEN payload_node_count END,payload_node_bytes=NULL
      WHERE workspace_id=? AND seq IN (SELECT CAST(key AS INTEGER) FROM json_each(?))
        AND payload_codec<>? AND event_sha256 IS NOT NULL
        AND NOT EXISTS(SELECT 1 FROM events d WHERE d.payload_anchor_seq=events.seq)`)
      .bind(JSON.stringify(id), ARCHIVE_CODEC, lengths, FRAME_CODEC, workspace, lengths, ARCHIVE_CODEC);
  const inline = stores.size ? [] : [
    db.prepare(`INSERT INTO event_payload_archives VALUES(?,?,?,?)`)
      .bind(id, workspace, raw.length, packed),
  ];
  const cleanup = stores.size ? [] : [
    db.prepare(`DELETE FROM event_payload_archives WHERE workspace_id=? AND archive_id=?
      AND NOT EXISTS(SELECT 1 FROM events WHERE workspace_id=? AND seq IN
        (SELECT CAST(key AS INTEGER) FROM json_each(?)) AND payload_codec=? AND payload_json=?)`)
      .bind(workspace,id,workspace,lengths,ARCHIVE_CODEC,JSON.stringify(id)),
  ];
  const results = await db.batch([...inline, publish, ...cleanup, advance(cursor)]);
  const meta = results[inline.length].meta;
  return {
    archived: meta.changes,
    savedBytes: meta.changes === rows.length ? savedBytes : 0,
    databaseBytes: meta.size_after,
  };
}
