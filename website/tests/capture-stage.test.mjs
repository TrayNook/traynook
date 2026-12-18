import assert from 'node:assert/strict';
import test from 'node:test';
import { columnsFor, positionPanel, visibleApps } from '../src/scripts/capture-stage.mjs';
import { initialLayout, moveItem } from '../src/scripts/practice-layout.mjs';

test('the gear uses the first slot and a narrow desktop can wrap early', () => {
  assert.equal(columnsFor(5, 10, 500, 60), 6);
  assert.equal(columnsFor(4, 2, 500, 60), 2);
  assert.equal(columnsFor(4, 10, 219, 44), 4);
  assert.equal(columnsFor(0, 10, 400, 44), 1);
  assert.equal(columnsFor(4, 10, 0, 44), 1);
});

test('the tip stays under the clicked control even at the edges of the desktop', () => {
  for (const [anchor, expected] of [[74, 8], [220, 100], [385, 152]]) {
    const { left, arrow } = positionPanel(anchor, 240, 400);
    assert.equal(left, expected);
    assert.equal(left + arrow, anchor);
  }
});

test('opening one app brings only that item into view and closing restores the saved menu', () => {
  const saved = { menu: ['spotify'], dropdown: ['plane', 'discord', 'pink'], hidden: ['blue'] };
  assert.deepEqual(visibleApps(saved, 'plane'), ['spotify', 'plane']);
  assert.deepEqual(visibleApps(saved, null), ['spotify']);
  assert.deepEqual(visibleApps(saved, 'spotify'), ['spotify']);
  assert.deepEqual(visibleApps(saved, 'blue'), ['spotify']);
  assert.deepEqual(saved.dropdown, ['plane', 'discord', 'pink']);
});

test('moving an app from the menu bar to Always Hidden keeps it out of the bar', () => {
  const hidden = moveItem(initialLayout(), 'spotify', 'hidden');
  assert.deepEqual(visibleApps(hidden, null), []);
  assert.deepEqual(visibleApps(hidden, 'plane'), ['plane']);
});
