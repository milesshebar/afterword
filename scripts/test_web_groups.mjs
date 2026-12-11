// Tests for the web page's group helpers (run: node scripts/test_web_groups.mjs). The helpers are the block between the
// "BEGIN pure group helpers" and "END pure group helpers" markers in web/app.js, evaluated here without a browser.
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';

const src = readFileSync(new URL('../web/app.js', import.meta.url), 'utf8');
const block = src.slice(src.indexOf('// BEGIN pure group helpers'), src.indexOf('// END pure group helpers'));
assert.ok(block.length > 100, 'helper block found');
const ctx = {};
vm.createContext(ctx);
vm.runInContext(block + '\n;globalThis.H = { groupMembersLine, groupInfoParts };', ctx);
const H = ctx.H;
let n = 0;
const t = (name, f) => { f(); n++; console.log('ok', name); };

t('a hand-set group lists its members as given and says its lines are not named', () => {
  assert.equal(H.groupMembersLine(['Alice Example']), 'Members (by hand): Alice Example');
  assert.equal(H.groupMembersLine(['Alice Example', 'Bob Example', 'Casey']), 'Members (by hand): Alice Example, Bob Example and Casey');
  const g = H.groupInfoParts({ byHand: true, members: ['Alice Example', 'Bob Example'] }, true);
  assert.equal(g.line, 'Members (by hand): Alice Example and Bob Example');
  assert.match(g.note, /Member A and Member B/);
});

t('a hand-set group with no members still says it is one; an ordinary group shows nothing extra', () => {
  assert.equal(H.groupInfoParts({ byHand: true, members: [] }, true).line, 'Group chat (set by hand)');
  assert.equal(H.groupInfoParts({ members: ['Alice Example', 'Bob Example'] }, true), null);
  assert.equal(H.groupMembersLine([]), null);
  assert.equal(H.groupMembersLine(undefined), null);
});

t('a person page lists their group chats, the hand-set ones marked', () => {
  assert.equal(H.groupInfoParts({ groups: [] }, false), null);
  assert.equal(H.groupInfoParts({}, false), null);
  const p = H.groupInfoParts({ groups: [{ id: 7, title: 'Weekend Plans', messages: 1200 }, { id: 9, title: 'Study group', messages: 5, byHand: true }] }, false);
  assert.equal(p.label, 'Group chats:');
  assert.deepEqual(p.chats.map(c => [c.id, c.title]), [[7, 'Weekend Plans'], [9, 'Study group (by hand)']]);
  assert.match(p.chats[1].hint, /set by hand/);
});

console.log(n + ' tests passed');
