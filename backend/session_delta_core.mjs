import { canonical } from './worker.js';

const REPLACE = 0;
const APPEND = 1;
const UPDATE_MAP = 2;
const encoder = new TextEncoder();
const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const isJsonNull = value => value === null || (typeof value === 'number' && !Number.isFinite(value));
const copy = value => Object.assign(Object.create(null), value);
const bytesOf = text => encoder.encode(text).length;
const invalidPatch = () => new TypeError('invalid_session_delta');

function sessionOf(payload) {
  if (!isObject(payload) || !Object.hasOwn(payload, 'session') || !isObject(payload.session)) {
    throw new TypeError('invalid_session_payload');
  }
  return payload.session;
}

// Worker canonicalization sorts all object keys and uses JSON.stringify for
// scalars. Parsed non-finite numbers (such as 1e309) canonicalize as null.
function sameJson(left, right) {
  if (left === right) return true;
  if (left === null || right === null || typeof left !== 'object' || typeof right !== 'object') {
    return isJsonNull(left) && isJsonNull(right);
  }
  if (Array.isArray(left)) {
    return Array.isArray(right) && left.length === right.length
      && left.every((value, index) => sameJson(value, right[index]));
  }
  if (Array.isArray(right)) return false;
  const keys = Object.keys(left);
  return keys.length === Object.keys(right).length
    && keys.every(key => Object.hasOwn(right, key) && sameJson(left[key], right[key]));
}

function fieldPatch(before, after) {
  const replacement = [REPLACE, after];
  if (Array.isArray(before) && Array.isArray(after) && before.length < after.length
      && before.every((value, index) => sameJson(value, after[index]))) {
    return [APPEND, after.slice(before.length)];
  }
  if (!isObject(before) || !isObject(after)) return replacement;

  const updates = Object.create(null);
  for (const [key, value] of Object.entries(after)) {
    if (!Object.hasOwn(before, key) || !sameJson(before[key], value)) updates[key] = value;
  }
  const removals = Object.keys(before).filter(key => !Object.hasOwn(after, key));
  const delta = [UPDATE_MAP, updates, removals];
  return bytesOf(canonical(delta)) < bytesOf(canonical(replacement)) ? delta : replacement;
}

/** Inputs are immutable, parsed JSON payloads. The caller supplies the full anchor for this session. */
export function createSessionDelta(anchorPayload, currentPayload) {
  const anchor = sessionOf(anchorPayload);
  const current = sessionOf(currentPayload);
  const outside = copy(currentPayload);
  delete outside.session;
  const changes = Object.create(null);
  for (const [key, value] of Object.entries(current)) {
    if (!Object.hasOwn(anchor, key)) changes[key] = [REPLACE, value];
    else if (!sameJson(anchor[key], value)) changes[key] = fieldPatch(anchor[key], value);
  }
  const removals = Object.keys(anchor).filter(key => !Object.hasOwn(current, key));
  return [outside, removals, changes];
}

function copyWithout(base, removals, updates) {
  if (!Array.isArray(removals) || !isObject(updates)) throw invalidPatch();
  const result = copy(base);
  for (const key of removals) {
    if (typeof key !== 'string' || !Object.hasOwn(result, key) || Object.hasOwn(updates, key)) {
      throw invalidPatch();
    }
    delete result[key];
  }
  return result;
}

function applyField(anchor, key, operation) {
  if (!Array.isArray(operation)) throw invalidPatch();
  const [tag, value, removals] = operation;
  if (tag === REPLACE && operation.length === 2) return value;
  if (!Object.hasOwn(anchor, key)) throw invalidPatch();
  const previous = anchor[key];
  if (tag === APPEND && operation.length === 2 && Array.isArray(previous)
      && Array.isArray(value) && value.length > 0) {
    return previous.concat(value);
  }
  if (tag === UPDATE_MAP && operation.length === 3 && isObject(previous)) {
    return Object.assign(copyWithout(previous, removals, value), value);
  }
  throw invalidPatch();
}

/** Bounds the canonical output. The caller separately bounds and authenticates each stored input. */
export function applySessionDelta(anchorPayload, patch, {maxExpandedBytes = 131072} = {}) {
  const anchor = sessionOf(anchorPayload);
  if (!Number.isSafeInteger(maxExpandedBytes) || maxExpandedBytes < 0) {
    throw new RangeError('invalid_session_delta_byte_limit');
  }
  if (!Array.isArray(patch) || patch.length !== 3) throw invalidPatch();
  const [outside, removals, changes] = patch;
  if (!isObject(outside) || Object.hasOwn(outside, 'session')) throw invalidPatch();
  const session = copyWithout(anchor, removals, changes);
  for (const [key, operation] of Object.entries(changes)) {
    session[key] = applyField(anchor, key, operation);
  }
  const payload = copy(outside);
  payload.session = session;
  const text = canonical(payload);
  const bytes = bytesOf(text);
  if (bytes > maxExpandedBytes) throw new RangeError('session_delta_expansion_exceeds_limit');
  return {payload, text, bytes};
}
