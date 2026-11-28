export const FRAME_CODEC = 'session-frame-v1';
export const FRAME_HASH_DOMAIN = 'shici-session-field-v1\0';
const definitionFields = [
  'questions', 'sense_ids', 'lesson_sense_ids', 'required_kinds_by_sense',
  'review_sense_ids', 'spacing_helper_sense_ids', 'direct_test', 'blind_test',
  'content_version',
];
const maxAttempts = 256;
const attemptsPerPart = 4;
const detailFields = ['completed_lesson_fingerprints'];
const maxParts = 1024;
const maxPartBytes = 131072;
const encoder = new TextEncoder();
const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const isPartId = value => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value);

export class SessionFrameError extends Error {
  constructor(code = 'invalid_session_frame') {
    super(code);
    this.code = code;
  }
}

export async function splitSessionFrame(payload, reference) {
  const original = payload.session;
  if (!isObject(original)) return null;
  const { attempts, last_attempt: last } = original;
  if (Array.isArray(attempts) && (attempts.length > maxAttempts || !attempts.every(isObject))) return null;
  const session = {...original};
  const definition = Object.create(null);
  for (const key of definitionFields) {
    if (!Object.hasOwn(session,key)) continue;
    definition[key] = session[key];
    delete session[key];
  }
  const definitionId = await reference(definition);
  let attemptIds = null, lastId = null;
  if (Array.isArray(attempts)) {
    delete session.attempts;
    attemptIds = [];
    for (let i=0;i<attempts.length;i+=attemptsPerPart) {
      attemptIds.push(await reference({attempts:attempts.slice(i,i+attemptsPerPart)}));
    }
  }
  if (isObject(last)) {
    delete session.last_attempt;
    lastId = attemptIds?.length && JSON.stringify(attempts.at(-1))===JSON.stringify(last)
      ? true : await reference(last);
  }
  const details = Object.fromEntries(detailFields.filter(key=>Object.hasOwn(session,key)).map(key=>[key,session[key]]));
  let detailId = null;
  if (encoder.encode(JSON.stringify(details)).length > 256) {
    for (const key of Object.keys(details)) delete session[key];
    detailId = await reference(details);
  }
  return [{...payload,session}, definitionId, attemptIds, lastId, detailId];
}

function frameIds(frame) {
  if (!Array.isArray(frame) || frame.length !== 5 ||
      !isObject(frame[0]) || !isObject(frame[0].session) || !isPartId(frame[1]) ||
      (frame[2] !== null && (!Array.isArray(frame[2]) ||
        frame[2].length > maxAttempts/attemptsPerPart || !frame[2].every(isPartId))) ||
      (frame[3] !== null && frame[3] !== true && !isPartId(frame[3])) ||
      (frame[4] !== null && !isPartId(frame[4]))) {
    throw new SessionFrameError();
  }
  return [frame[1], ...(frame[2] ?? []), ...(isPartId(frame[3]) ? [frame[3]] : []),
    ...(frame[4] === null ? [] : [frame[4]])];
}

function restoreFrame(frame, parts) {
  const [body, definitionId, attemptIds, lastId, detailId] = frame;
  const find = id => {
    const part = parts.get(id);
    if (!part) throw new SessionFrameError('session_part_missing');
    return part.value;
  };
  const session = {...body.session};
  const definition = find(definitionId);
  if (Object.keys(definition).some(key => !definitionFields.includes(key) || Object.hasOwn(session,key)) ||
      (attemptIds !== null && Object.hasOwn(session,'attempts')) ||
      (lastId !== null && Object.hasOwn(session,'last_attempt'))) {
    throw new SessionFrameError();
  }
  Object.assign(session,definition);
  if (attemptIds !== null) {
    session.attempts = attemptIds.flatMap(id=>{
      const chunk = find(id).attempts;
      if (!Array.isArray(chunk) || !chunk.length || chunk.length>attemptsPerPart ||
          !chunk.every(isObject)) throw new SessionFrameError();
      return chunk;
    });
  }
  if (lastId === true) {
    if (!attemptIds?.length) throw new SessionFrameError();
    session.last_attempt = session.attempts.at(-1);
  } else if (lastId !== null) session.last_attempt = find(lastId);
  if (detailId !== null) {
    const details = find(detailId);
    if (Object.keys(details).some(key=>!detailFields.includes(key)||Object.hasOwn(session,key))) {
      throw new SessionFrameError();
    }
    Object.assign(session,details);
  }
  return {...body,session};
}

function partFromText(id, text) {
  if (typeof text !== 'string') throw new SessionFrameError();
  const bytes = encoder.encode(text).length;
  if (bytes === 0 || bytes > maxPartBytes) throw new SessionFrameError();
  let value;
  try { value = JSON.parse(text); } catch { throw new SessionFrameError(); }
  if (!isObject(value)) throw new SessionFrameError();
  return {node_sha256:id,node_json:text,canonical_bytes:bytes,value};
}

export async function loadFrameParts(db, workspaceId, frames, provided = [], hash, readPart) {
  const ids = new Set(frames.flatMap(frameIds));
  if (ids.size > maxParts || !Array.isArray(provided) || provided.length > ids.size) {
    throw new SessionFrameError();
  }
  const parts = new Map();
  const supplied = new Map();
  for (const entry of provided) {
    if (!Array.isArray(entry) || entry.length !== 2 ||
        !ids.has(entry[0]) || supplied.has(entry[0])) throw new SessionFrameError();
    const part = partFromText(entry[0],entry[1]);
    if (await hash(FRAME_HASH_DOMAIN+part.node_json) !== part.node_sha256) throw new SessionFrameError();
    parts.set(part.node_sha256,part);
    supplied.set(part.node_sha256,part);
  }
  const missing = [...ids].filter(id => !parts.has(id));
  if (missing.length) {
    const result = await db.prepare(`SELECT node_sha256,node_json,canonical_bytes FROM session_payload_nodes
      WHERE workspace_id=? AND node_sha256 IN (SELECT value FROM json_each(?))`)
      .bind(workspaceId,JSON.stringify(missing)).all();
    for (const row of result.results) {
      const part = partFromText(row.node_sha256,readPart ? await readPart(row) : row.node_json);
      if (part.canonical_bytes !== row.canonical_bytes) {
        throw new SessionFrameError();
      }
      parts.set(part.node_sha256,part);
    }
  }
  if (parts.size !== ids.size) throw new SessionFrameError('session_part_missing');
  return {
    supplied,
    restore: frame => restoreFrame(frame,parts),
  };
}
