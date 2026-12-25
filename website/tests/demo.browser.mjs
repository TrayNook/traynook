import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

let browser;
before(async () => { browser = await chromium.launch({ channel: 'chrome' }); });
after(async () => { await browser?.close(); });

// Keep failures visible in the Actions summary even without access to the full runner log.
test.afterEach(t => {
  if (!process.env.GITHUB_ACTIONS || t.passed) return;
  const line = t.error?.stack?.match(/demo\.browser\.mjs:(\d+)/)?.[1] ?? 1;
  const detail = t.error?.message?.split('\n')[0].slice(0, 180).replaceAll('%', '%25');
  console.error(`::error file=website/tests/demo.browser.mjs,line=${line}::${t.name} — ${detail || 'Failed'}`);
});

async function openDemo(t, { locale = 'en', casks, viewport = { width: 1440, height: 900 }, reducedMotion } = {}) {
  const page = await browser.newPage({ viewport, deviceScaleFactor: 2.4, reducedMotion });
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
  return page;
}

test('the drag hint waits for Telegram to be visible and yields to the visitor', async t => {
  const page = await openDemo(t, { locale: 'ru', viewport: { width: 390, height: 560 }, reducedMotion: 'no-preference' });
  const telegram = page.locator('[data-practice-item=plane]');
  const hint = page.locator('[data-id=plane].drag-hint');
  assert.ok(await page.locator('.demo-arrow').isVisible());
  assert.equal(await page.locator('.hero-actions button').count(), 0);
  assert.equal(await hint.count(), 0);
  await telegram.scrollIntoViewIfNeeded();
  await hint.waitFor({ timeout: 3000 });
  assert.ok(await hint.evaluate(row => row.getAnimations({ subtree: true }).length > 0));
  assert.equal(await telegram.getAttribute('aria-pressed'), 'false');
  assert.ok(await page.locator('[data-undo]').isHidden());
  await telegram.focus();
  assert.equal(await hint.count(), 0);
  await telegram.press('ArrowLeft');
  assert.ok(await page.locator('[data-menu-apps] [data-slot=plane]').isVisible());
});

test('Settings resizes only at the bottom, including while the frame is animating', async t => {
  for (const [width, locale, reducedMotion] of [[1440, 'en', 'no-preference'], [320, 'ru', 'reduce']]) {
    const page = await openDemo(t, { locale, reducedMotion, viewport: { width, height: 1150 } });
    const settings = page.locator('[data-layout-practice]');
    const cue = page.locator('.demo-label');
    assert.ok(await cue.isVisible());
    assert.equal(await cue.textContent(), locale === 'ru' ? 'Перетащите значок' : 'Drag an icon');
    const initial = await settings.boundingBox();
    const desktop = await page.locator('[data-desktop]').boundingBox();
    assert.equal(await settings.evaluate(el => getComputedStyle(el).transitionDuration),
      reducedMotion === 'reduce' ? '0s' : '0.18s');
    if (reducedMotion === 'reduce') {
      assert.equal(await page.locator('.overview').evaluate(el => el.getAnimations({ subtree: true }).length), 0);
    }

    async function resize(selector) {
      await page.click(selector);
      const frames = await settings.evaluate(async el => {
        const samples = [];
        // Let ResizeObserver report the new content size, then sample through the transition.
        do {
          await new Promise(requestAnimationFrame);
          const { x, y, width, height } = el.getBoundingClientRect();
          samples.push({ x, y, width, height, moving: el.getAnimations().length > 0 });
        } while (samples.length < 2 || samples.at(-1).moving);
        return samples;
      });
      for (const { x, y, width, moving } of frames) {
        assert.deepEqual([x, y, width], [initial.x, initial.y, initial.width], selector);
        if (reducedMotion === 'reduce') assert.ok(!moving);
      }
      assert.deepEqual(await page.locator('[data-desktop]').boundingBox(), desktop);
      return frames.at(-1).height;
    }
    const expanded = await resize('[data-details]');
    assert.ok(expanded > initial.height);
    assert.ok(await resize('nav [data-page=permissions]') < initial.height);
    assert.ok(await cue.isHidden());
    assert.ok(await resize('nav [data-page=general]') < initial.height);
    assert.equal(await resize('nav [data-page=layout]'), expanded);
    assert.ok(await cue.isVisible());
    assert.equal(await resize('[data-details]'), initial.height);
  }
});

test('hover and dropdown shadow cannot darken the menu bar', async t => {
  const page = await openDemo(t);
  await page.locator('[data-switch]').click();
  await page.evaluate(() => Promise.all(document.getAnimations().map(animation => animation.finished)));
  const box = await page.locator('.mac-bar').boundingBox();
  // At fractional scales Chrome re-antialiases the outer arc on repaint.
  // Compare the opaque area, including every control and the edge above the dropdown.
  const radius = await page.locator('.mac-bar').evaluate(bar => parseFloat(getComputedStyle(bar).borderTopLeftRadius));
  const clip = { x: box.x + radius, y: box.y + 1, width: box.width - 2 * radius, height: box.height - 2 };
  // The controls are white on a solid bar. A leaking shadow makes the background
  // darker, whereas a different PNG encoding or text antialiasing does not.
  const background = await page.locator('.mac-bar').evaluate(bar =>
    getComputedStyle(bar).backgroundColor.match(/\d+/g).map(Number));
  async function checkBar(state) {
    const png = await page.screenshot({ clip });
    const darkPixels = await page.evaluate(async ({ png, background }) => {
      const bitmap = await createImageBitmap(new Blob([png], { type: 'image/png' }));
      const { width, height } = bitmap;
      const ctx = new OffscreenCanvas(width, height).getContext('2d');
      ctx.drawImage(bitmap, 0, 0);
      bitmap.close();
      const { data } = ctx.getImageData(0, 0, width, height);
      let count = 0;
      for (let i = 0; i < data.length; i += 4) {
        if (data[i] < background[0] || data[i + 1] < background[1] || data[i + 2] < background[2]) count++;
      }
      return count;
    }, { png: new Uint8Array(png), background });
    assert.equal(darkPixels, 0, `${darkPixels} darkened menu bar pixels ${state}`);
  }
  await checkBar('with the dropdown open');
  for (const button of await page.locator('.dropdown-grid button').all()) {
    await button.hover();
    await checkBar('on hover');
  }
  await page.locator('.dropdown').evaluate(panel => { panel.style.boxShadow = 'none'; });
  await checkBar('without the dropdown shadow');
});

test('selecting an icon leaves every row and icon in place', async t => {
  const page = await openDemo(t);
  await page.emulateMedia({ reducedMotion: 'reduce' });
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

test('the picker, drag and native arrow keys update placement, order and undo history', async t => {
  const page = await openDemo(t);
  const item = id => page.locator('[data-practice-item=' + id + ']');
  const menu = () => page.locator('[data-menu-apps] button').evaluateAll(nodes => nodes.map(n => n.dataset.slot));
  assert.deepEqual(await menu(), ['spotify']);
  await page.locator('[data-id=plane] select').selectOption('menu');
  assert.deepEqual(await menu(), ['plane', 'spotify']);
  await page.locator('[data-undo]').click();
  assert.deepEqual(await menu(), ['spotify']);
  await page.locator('[data-redo]').click();
  await item('plane').press('ArrowDown');
  assert.deepEqual(await menu(), ['spotify', 'plane']);
  await item('plane').press('ArrowRight');
  await item('plane').press('ArrowUp');
  await item('discord').dragTo(page.locator('[data-practice-group=hidden] .section-title'));
  await page.locator('[data-switch]').click();
  assert.deepEqual(await menu(), ['spotify']);
  assert.deepEqual(await page.locator('.dropdown-grid button').evaluateAll(nodes => nodes.map(n => n.dataset.slot)),
    ['settings', 'plane', 'pink']);
  await page.locator('#grid [data-slot=plane]').click();
  assert.deepEqual(await menu(), ['spotify', 'plane']);
  await page.keyboard.press('Escape');
  assert.deepEqual(await menu(), ['spotify']);
});

test('both locales start with Launch at Login checked and reset the demo locally', async t => {
  for (const locale of ['en', 'ru']) {
    const page = await openDemo(t, { locale });
    await page.setViewportSize({ width: locale === 'ru' ? 320 : 1280, height: 900 });
    await page.selectOption('#theme-select', locale === 'ru' ? 'dark' : 'light');
    assert.ok(await page.locator('[data-panel=layout]').isVisible());
    await page.click('nav [data-page=general]');
    const login = page.locator('[data-login]');
    assert.ok(await login.isChecked());
    await login.uncheck();
    await page.fill('[data-capacity]', '2');
    const before = await page.locator('[data-switch]').boundingBox();
    await page.locator('[data-capacity]').blur();
    assert.deepEqual(await page.locator('[data-switch]').boundingBox(), before, 'blur moved the dropdown button');
    await page.click('[data-switch]');
    assert.ok(await page.locator('#grid').isVisible());
    assert.equal(await page.locator('#grid').evaluate(grid => getComputedStyle(grid).gridTemplateColumns.split(' ').length), 2);
    await page.click('[data-slot=settings]');
    await page.click('nav [data-page=general]');
    assert.ok(!await login.isChecked());
    await page.click('.tools [data-reset]');
    await page.click('nav [data-page=general]');
    assert.ok(await login.isChecked());
    assert.equal(await page.inputValue('[data-capacity]'), '10');
    const overflow = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth);
    assert.equal(overflow, 0, `${locale} page overflows by ${overflow}px`);
  }
});

test('protected and offline items stay out of the dropdown, including after showing all', async t => {
  const page = await openDemo(t);
  await page.click('[data-details]');
  assert.ok(await page.isVisible('[data-protected]'));
  await page.selectOption('[data-id=cloud] select', 'dropdown');
  await page.click('.window [data-reveal]');
  assert.equal(await page.locator('[data-menu-apps] button').count(), 5);
  for (const width of [1440, 990, 390, 320]) {
    await page.setViewportSize({ width, height: 900 });
    assert.ok(await page.locator('.mac-bar').evaluate(bar => bar.scrollWidth <= bar.clientWidth),
      `clock clipped at ${width}px`);
  }
  await page.click('[data-switch]');
  assert.equal(await page.locator('[data-menu-apps] button').count(), 1);
  assert.equal(await page.locator('#grid button').count(), 4);
  await page.click('[data-slot=settings]');
  await page.click('#more');
  await page.click('[data-move-all]');
  await page.click('[data-switch]');
  assert.ok(await page.isVisible('[data-empty]'));
  assert.equal(await page.locator('#grid button').count(), 1);
  await page.click('[data-slot=settings]');
  assert.ok(await page.isVisible('[data-panel=layout]'));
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
