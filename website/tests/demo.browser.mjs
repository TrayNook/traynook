import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

let browser;
before(async () => { browser = await chromium.launch({ channel: 'chrome' }); });
after(async () => { await browser?.close(); });

async function openDemo(t, { locale = 'en', casks } = {}) {
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 2.4 });
  t.after(() => page.close());
  // Serve the build from disk, including root-relative assets, without a server.
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    if (casks && url.href === 'https://api.github.com/repos/TrayNook/homebrew-tap/git/trees/master?recursive=1') {
      return route.fulfill({ json: { tree: casks.map(path => ({ path })), truncated: false },
        headers: { 'Access-Control-Allow-Origin': '*' } });
    }
    if (url.origin !== 'https://traynook.test') return route.abort();
    const path = url.pathname.endsWith('/') ? url.pathname + 'index.html' : url.pathname;
    return route.fulfill({ path: fileURLToPath(new URL('../dist' + path, import.meta.url)) });
  });
  await page.goto('https://traynook.test/' + locale + '/');
  await page.locator('[data-desktop]:not([inert])').waitFor();
  await page.evaluate(() => Promise.all(document.getAnimations().map(animation => animation.finished)));
  return page;
}

test('hover and dropdown shadow cannot darken any part of the menu bar', async t => {
  const page = await openDemo(t);
  const box = await page.locator('.mac-bar').boundingBox();
  // Exclude the fractional bottom edge shared with the wallpaper.
  const capture = () => page.screenshot({ clip: { ...box, height: box.height - 1 } });
  const baseline = await capture();
  for (const button of await page.locator('.dropdown-grid button').all()) {
    await button.hover();
    assert.ok(baseline.equals(await capture()), 'menu bar changed on hover');
  }
  // Force a repaint of the overlapping shadow even on GPUs that never flicker.
  await page.locator('.dropdown').evaluate(panel => { panel.style.boxShadow = 'none'; });
  assert.ok(baseline.equals(await capture()), 'dropdown shadow painted over the menu bar');
});

test('selecting an icon leaves every row and icon in place', async t => {
  const page = await openDemo(t);
  await page.emulateMedia({ reducedMotion: 'reduce' });
  await page.locator('[data-slot=settings]').click();
  await page.locator('[data-practice-item=spotify]').dragTo(page.locator('[data-practice-group=menu]'));
  await page.locator('[data-practice-item=discord]').dragTo(page.locator('[data-practice-group=hidden]'));
  const item = page.locator('[data-practice-item=blue]');
  const positions = () => page.locator('[data-practice-group], [data-practice-item]').evaluateAll(nodes =>
    nodes.map(n => {
      const { x, y } = n.getBoundingClientRect();
      return [x, y];
    }));
  for (const width of [1440, 390, 320]) {
    await page.setViewportSize({ width, height: 900 });
    await item.scrollIntoViewIfNeeded();
    const before = await positions();
    await item.click();
    assert.equal(await item.getAttribute('aria-pressed'), 'true');
    assert.deepEqual(await positions(), before, `selection shifted the layout at ${width}px`);
    await item.press('Escape');
    assert.deepEqual(await positions(), before);
  }
  assert.equal(await page.locator('[data-show-items], [data-move-here]').count(), 0);
});

test('drag, tap and keyboard moves update the menu bar and dropdown', async t => {
  const page = await openDemo(t);
  const item = id => page.locator(`[data-practice-item="${id}"]`);
  const row = group => page.locator(`[data-practice-group="${group}"] .practice-label`);
  const menu = () => page.locator('[data-menu-apps] button').evaluateAll(nodes => nodes.map(n => n.dataset.slot));
  await page.locator('[data-slot=settings]').click();
  await item('spotify').dragTo(row('menu'));
  assert.deepEqual(await menu(), ['spotify']);
  await item('discord').click();
  await row('hidden').click();
  await item('blue').press('ArrowUp');
  assert.deepEqual(await menu(), ['spotify', 'blue']);
  await item('blue').press('ArrowDown');
  await item('blue').press('ArrowLeft');
  await page.locator('.practice .done').click();
  assert.deepEqual(await menu(), ['spotify']);
  assert.deepEqual(await page.locator('.dropdown-grid button').evaluateAll(nodes => nodes.map(n => n.dataset.slot)),
    ['settings', 'pink', 'blue', 'plane']);
});

test('Homebrew action opens the localized command, including before the first stable release', async t => {
  for (const [locale, casks, state] of [
    ['en', [], 'pending'],
    ['ru', ['Casks', 'Casks/traynook@1.0.0-rc.1.rb'], 'pending'],
    ['en', ['Casks', 'Casks/traynook.rb'], 'available'],
    ['ru', ['Casks', 'Casks/traynook.rb'], 'available'],
  ]) {
    const page = await openDemo(t, { locale, casks });
    await page.setViewportSize({ width: locale === 'ru' ? 390 : 1024, height: 800 });
    await page.evaluate(() => {
      Object.defineProperty(navigator, 'clipboard', { value: { writeText: async text => { window.copied = text; } } });
    });
    await page.locator('.install-button').click();
    await page.waitForURL('**/#install');
    assert.equal(await page.locator('[href*="build-from-source"]').count(), 0);
    const note = page.locator('#install [data-install-note]');
    await page.waitForFunction(state => {
      const note = document.querySelector('#install [data-install-note]');
      return note.textContent === note.dataset[state];
    }, state);
    assert.ok(await note.isVisible());
    assert.equal(await page.locator('[data-versions]').getAttribute('href'),
      'https://github.com/TrayNook/homebrew-tap' + (casks.length ? '/tree/master/Casks' : ''));
    await page.locator('#install [data-copy-command]').click();
    assert.equal(await page.evaluate(() => window.copied), 'brew install --cask traynook/tap/traynook');
    assert.ok(await page.locator('#install .copy-success').isVisible());
  }
});
