import assert from 'node:assert/strict';
import test from 'node:test';
import { canonical } from '../worker.js';
import { applySessionDelta, createSessionDelta } from '../session_delta_core.mjs';

const wire = value => JSON.parse(JSON.stringify(value));

test('round-trips session patches and the complete outer payload from one full anchor', () => {
  const retained = '词条🙂'.repeat(80);
  const anchor = {
    obsoleteOuter: true,
    session: {
      id: 'same-session',
      kept: {list: [1, null, false]},
      attempts: [{question: 1, outcome: 'pass'}],
      reordered: [1, 2],
      shrank: [1, 2],
      metadata: {retained, change: 'before', remove: true},
      tinyMap: {remove: 1, change: true},
      stage: 'teaching',
      removed: 'source only',
    },
  };
  const current = {
    cancelled: false,
    future: {id: ['literal', {text: '"\\\n'}]},
    session: {
      id: 'same-session',
      kept: {list: [1, null, false]},
      attempts: [{outcome: 'pass', question: 1}, {question: 2, outcome: 'try'}],
      reordered: [2, 1, 3],
      shrank: [1],
      metadata: {change: 'after', retained, added: 3},
      tinyMap: {change: false},
      stage: null,
      newField: ['added'],
    },
  };
  const anchorBefore = canonical(anchor);
  const patch = wire(createSessionDelta(anchor, current));
  const [outside, removals, changes] = patch;
  assert.deepEqual(outside, {cancelled: false, future: current.future});
  assert.deepEqual(removals, ['removed']);
  assert.equal(Object.hasOwn(changes, 'kept'), false);
  assert.deepEqual(changes.attempts, [1, [current.session.attempts[1]]]);
  assert.deepEqual(changes.reordered, [0, [2, 1, 3]]);
  assert.deepEqual(changes.shrank, [0, [1]]);
  assert.deepEqual(changes.metadata, [2, {added: 3, change: 'after'}, ['remove']]);
  assert.deepEqual(changes.tinyMap, [0, {change: false}]);

  const decoded = applySessionDelta(anchor, patch);
  assert.equal(decoded.text, canonical(current));
  assert.equal(decoded.bytes, Buffer.byteLength(decoded.text));
  assert.deepEqual(wire(decoded.payload), current);
  assert.equal(canonical(anchor), anchorBefore);
  const later = {...current, session: {...current.session, stage: 'result'}};
  assert.equal(applySessionDelta(anchor, wire(createSessionDelta(anchor, later))).text, canonical(later));
});

test('retains reserved names and Worker canonical integer-key and number semantics', () => {
  const retained = JSON.stringify('留'.repeat(100));
  const anchor = JSON.parse(`{"session":{"id":"same","-0":-0,"overflow":1e309,
    "metadata":{"constructor":"delete","retained":${retained},"prototype":"before"},"__proto__":null,"10":0,"2":0}}`);
  const current = JSON.parse(`{"__proto__":"outside","constructor":null,"session":{"2":2,"10":10,
    "__proto__":{"literal":true},"prototype":"added","overflow":null,"-0":0,
    "metadata":{"__proto__":{"literal":true},"retained":${retained},"prototype":"after"},"id":"same"}}`);
  const patch = wire(createSessionDelta(anchor, current));
  const [, , changes] = patch;
  assert.equal(Object.hasOwn(changes, 'overflow'), false);
  assert.equal(Object.hasOwn(changes, '-0'), false);
  assert.equal(changes.metadata[0], 2);
  assert.deepEqual(changes.metadata[2], ['constructor']);
  const {payload, text} = applySessionDelta(anchor, patch);
  assert.equal(text, canonical(current));
  assert.match(text, /"10":10,"2":2/);
  assert.equal(Object.getPrototypeOf(payload), null);
  assert.equal(Object.getPrototypeOf(payload.session.metadata), null);
  assert.deepEqual(payload.session.metadata.__proto__, {literal: true});
  assert.equal(Object.hasOwn(payload.session.metadata, 'constructor'), false);
  assert.equal(payload.__proto__, 'outside');
  assert.equal(Object.prototype.literal, undefined);
});

test('rejects malformed operations, invalid deletions and ambiguous changes', () => {
  const anchor = {session: {list: [1], map: {one: 1}, scalar: 'source'}};
  for (const patch of [
    null,
    [[], [], {}],
    [{session: 'in envelope'}, [], {}],
    [{}, {}, {}],
    [{}, [], []],
    [{}, ['unknown'], {}],
    [{}, ['scalar', 'scalar'], {}],
    [{}, ['scalar'], {scalar: [0, 'conflicting']}],
    [{}, [], {scalar: [0, 'replacement', 'excess']}],
    [{}, [], {scalar: [1, [2]]}],
    [{}, [], {list: [1, []]}],
    [{}, [], {list: [1, {bad: 'tail'}]}],
    [{}, [], {missing: [1, [2]]}],
    [{}, [], {list: [2, {}, []]}],
    [{}, [], {map: [2, null, []]}],
    [{}, [], {map: [2, {}, [1]]}],
    [{}, [], {map: [2, {one: 2}, ['one']]}],
    [{}, [], {map: [2, {}, ['constructor']]}],
    [{}, [], {scalar: [99, null]}],
  ]) {
    assert.throws(() => applySessionDelta(anchor, patch), /invalid_session_delta/, JSON.stringify(patch));
  }
  assert.throws(() => createSessionDelta(anchor, {session: []}), /invalid_session_payload/);
  assert.throws(() => createSessionDelta(Object.create({session: {}}), anchor), /invalid_session_payload/);
});

test('enforces the canonical UTF-8 output size exact boundary', () => {
  const anchor = {session: {list: ['字🙂'.repeat(40)]}};
  const current = {session: {list: [...anchor.session.list, '复习']}, outer: '你好'};
  const patch = wire(createSessionDelta(anchor, current));
  const maxExpandedBytes = Buffer.byteLength(canonical(current));
  assert.equal(applySessionDelta(anchor, patch, {maxExpandedBytes}).bytes, maxExpandedBytes);
  assert.throws(
    () => applySessionDelta(anchor, patch, {maxExpandedBytes: maxExpandedBytes - 1}),
    /session_delta_expansion_exceeds_limit/,
  );
  assert.throws(() => applySessionDelta(anchor, patch, {maxExpandedBytes: 2.5}), /invalid_session_delta_byte_limit/);
});
