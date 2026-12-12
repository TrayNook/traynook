import assert from 'node:assert/strict';
import test from 'node:test';
import { initialLayout, insertionTarget, moveItem } from '../src/scripts/practice-layout.mjs';

test('dropping on either side of the midpoint chooses a position, including on wrapped rows', () => {
  const items = [
    { id: 'pink', left: 44, top: 0, bottom: 36, width: 36 },
    { id: 'spotify', left: 0, top: 44, bottom: 80, width: 36 },
    { id: 'plane', left: 44, top: 44, bottom: 80, width: 36 },
  ];
  assert.equal(insertionTarget(items, 61, 10), 'pink');
  assert.equal(insertionTarget(items, 63, 10), 'spotify');
  assert.equal(insertionTarget(items, 100, 40), 'spotify');
  assert.equal(insertionTarget(items, 19, 50), 'plane');
  assert.equal(insertionTarget(items, 75, 50), null);
  assert.equal(insertionTarget([], 0, 0), null);
});

test('a move changes only the selected icon and reset reconstructs the demo order', () => {
  const initial = initialLayout();
  const moved = moveItem(moveItem(initial, 'plane', 'menu'), 'pink', 'hidden');
  assert.deepEqual(moved, { menu: ['plane'], dropdown: ['blue', 'spotify', 'discord'], hidden: ['pink'] });
  const reset = initialLayout();
  assert.deepEqual(initial, reset);
  assert.deepEqual(reset.dropdown, ['blue', 'pink', 'spotify', 'discord', 'plane']);
});

test('drop before an icon reorders within a lane or moves between lanes', () => {
  const initial = initialLayout();
  const reordered = moveItem(initial, 'plane', 'dropdown', 'blue');
  assert.deepEqual(reordered.dropdown, ['plane', 'blue', 'pink', 'spotify', 'discord']);
  const allInMenu = ['blue', 'pink', 'spotify', 'discord', 'plane'].reduce((state, id) => moveItem(state, id, 'menu'), initial);
  assert.deepEqual(allInMenu.dropdown, []);
  const movedBack = moveItem(moveItem(allInMenu, 'pink', 'dropdown'), 'plane', 'dropdown', 'pink');
  assert.deepEqual(movedBack.dropdown, ['plane', 'pink']);
});

test('unrelated drags, invalid destinations, and unchanged drops keep the same state', () => {
  const layout = initialLayout();
  for (const [id, group, before] of [
    ['other', 'menu'], ['blue', 'elsewhere'], ['blue', 'menu', 'plane'],
    ['pink', 'dropdown', 'pink'], ['blue', 'dropdown', 'pink'], ['plane', 'dropdown'],
  ]) {
    assert.equal(moveItem(layout, id, group, before), layout);
  }
});
