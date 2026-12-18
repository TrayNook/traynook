import assert from 'node:assert/strict';
import test from 'node:test';
import { initialLayout, insertionTarget, moveItem } from '../src/scripts/practice-layout.mjs';

test('a vertical drag changes order only after crossing the row midpoint', () => {
  const items = [{ id: 'pink', top: 0, bottom: 36 }, { id: 'plane', top: 36, bottom: 72 }];
  assert.equal(insertionTarget(items, 17), 'pink');
  assert.equal(insertionTarget(items, 18), 'plane');
  assert.equal(insertionTarget(items, 54), null);
  assert.equal(insertionTarget([], 0), null);
});

test('moving an app preserves unrelated rows and leaves the original layout intact', () => {
  const initial = initialLayout();
  const moved = moveItem(moveItem(initial, 'plane', 'menu'), 'pink', 'hidden');
  assert.deepEqual(moved, { menu: ['spotify', 'plane'], dropdown: ['discord'], hidden: ['blue', 'cloud', 'pink'] });
  assert.deepEqual(initial, initialLayout());
  assert.deepEqual(initial.dropdown, ['plane', 'discord', 'pink']);
});

test('drop before a row reorders within a section or moves between sections', () => {
  const reordered = moveItem(initialLayout(), 'pink', 'dropdown', 'plane');
  assert.deepEqual(reordered.dropdown, ['pink', 'plane', 'discord']);
  const pinned = moveItem(reordered, 'pink', 'menu', 'spotify');
  assert.deepEqual(pinned.menu, ['pink', 'spotify']);
  assert.deepEqual(pinned.dropdown, ['plane', 'discord']);
});

test('unrelated drags, invalid destinations, and unchanged drops keep the same state', () => {
  const layout = initialLayout();
  for (const [id, group, before] of [
    ['other', 'menu'], ['blue', 'elsewhere'], ['blue', 'menu', 'plane'],
    ['pink', 'dropdown', 'pink'], ['plane', 'dropdown', 'discord'], ['pink', 'dropdown'],
  ]) {
    assert.equal(moveItem(layout, id, group, before), layout);
  }
});
