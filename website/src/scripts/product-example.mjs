import { columnsFor, positionPanel, visibleApps } from './capture-stage.mjs';
import { setupPractice } from './practice-layout.mjs';

function hintAtDragging(root) {
  if (matchMedia('(prefers-reduced-motion: reduce)').matches) return;
  const row = root.querySelector('[data-id="plane"]');
  const controller = new AbortController();
  const { signal } = controller;
  // On small screens the suggested Telegram row can start below the fold.
  const observer = new IntersectionObserver(([entry]) => {
    if (signal.aborted || entry.intersectionRatio < .75) return;
    observer.disconnect();
    row.classList.add('drag-hint');
  }, { threshold: .75 });
  observer.observe(row);

  function stop() {
    controller.abort();
    observer.disconnect();
    row.classList.remove('drag-hint');
  }
  root.addEventListener('pointerdown', stop, { signal });
  root.addEventListener('focusin', stop, { signal });
  row.addEventListener('animationend', stop, { signal });
  row.addEventListener('animationcancel', stop, { signal });
}

function enableExample(root) {
  const desktop = root.querySelector('[data-desktop]');
  const activeApp = root.querySelector('[data-active-app]');
  const launcher = root.querySelector('[data-tray-toggle]');
  const menu = root.querySelector('[data-menu-apps]');
  const dropdown = root.querySelector('#drop');
  const grid = dropdown.querySelector('[data-drop-icons]');
  const gear = grid.querySelector('[data-slot="settings"]');
  const apps = new Map([...grid.querySelectorAll('[data-slot]:not([data-slot="settings"])')]
    .map(button => [button.dataset.slot, button]));
  const appMenu = root.querySelector('[data-app-menu]');
  const trayMenu = root.querySelector('[data-tray-menu]');
  const instruction = root.querySelector('[data-instruction]');
  const settings = root.querySelector('[data-layout-practice]');
  const switchView = root.querySelector('[data-switch]');
  const labels = JSON.parse(root.dataset.messages);
  const practice = JSON.parse(root.dataset.practiceLabels);
  let view = 'layout';
  let active = null;
  let revealed = false;

  const layout = setupPractice(settings, practice, {
    onChange: render,
    onDone() { show('closed', launcher); },
  });

  function position() {
    const panel = desktop.querySelector(':scope > .popup:not([hidden])');
    if (!panel) return;
    if (view === 'dropdown') {
      const width = desktop.clientWidth - 16 - 2 * parseFloat(getComputedStyle(dropdown).paddingLeft);
      const columns = columnsFor(layout.items.dropdown.length, layout.capacity, width, gear.offsetWidth);
      grid.style.gridTemplateColumns = `repeat(${columns}, var(--slot))`;
    }
    const anchor = active ? menu.querySelector(`[data-slot="${active}"]`) : launcher;
    const rect = anchor.getBoundingClientRect();
    const center = rect.left - desktop.getBoundingClientRect().left + rect.width / 2;
    const { left, arrow } = positionPanel(center, panel.offsetWidth, desktop.clientWidth);
    panel.style.left = `${left}px`;
    panel.style.setProperty('--tip', `${arrow}px`);
  }

  function render(message) {
    const items = layout.items;
    const open = view === 'dropdown';
    const concealed = items.dropdown.length + items.hidden.length > 0;
    if (!concealed || open) revealed = false;
    const visible = revealed ? Object.values(items).flat() : visibleApps(items, active);
    activeApp.textContent = view === 'closed' ? 'Finder' : 'TrayNook';
    desktop.dataset.count = visible.length;
    menu.classList.add('glyph');
    menu.replaceChildren(...visible.map(id => apps.get(id).cloneNode(true)));
    menu.querySelector(`[data-slot="${active}"]`)?.setAttribute('aria-expanded', 'true');
    launcher.setAttribute('aria-expanded', String(open));
    dropdown.hidden = !open;
    trayMenu.hidden = view !== 'context';
    appMenu.hidden = view !== 'app';
    switchView.firstElementChild.hidden = settings.hidden;
    switchView.lastElementChild.hidden = !settings.hidden;
    settings.querySelector('[data-heading]').textContent = revealed ? 'Saved layout' : 'Arrange icons';
    settings.querySelector('[data-hint]').textContent = revealed
      ? 'Items are visible. Opening the tray resumes your saved layout.'
      : 'Drag to reorder or choose a destination beside each app.';
    for (const button of desktop.querySelectorAll('[data-reveal]')) {
      button.hidden = !concealed;
      button.textContent = revealed ? 'Resume Layout' : 'Show All Temporarily';
    }
    if (open) {
      grid.classList.toggle('glyph', layout.glyphs);
      grid.replaceChildren(gear, ...items.dropdown.map(id => apps.get(id)));
      dropdown.querySelector('[data-empty]').hidden = items.dropdown.length !== 0;
    }
    if (active) appMenu.querySelector('[data-app-name]').textContent = practice.names[active];
    const hints = {
      dropdown: items.dropdown.length ? labels.open : labels.arrange,
      closed: labels.closed, app: labels.return, context: labels.context,
      layout: layout.hint,
    };
    instruction.textContent = message || hints[view];
    position();
  }

  function show(next, focus, id = null) {
    active = id;
    view = next;
    if (next === 'layout') layout.open();
    else layout.close();
    render();
    focus?.focus({ preventScroll: true });
  }

  function contextMenu(event) {
    event.preventDefault();
    show('context', trayMenu.querySelector('button'));
  }

  function openSettings() {
    show('layout');
    root.scrollIntoView({ block: 'nearest' });
  }

  launcher.addEventListener('contextmenu', contextMenu);
  launcher.addEventListener('click', event => {
    if (event.ctrlKey) return contextMenu(event);
    if (view === 'dropdown') show('closed', launcher);
    else show('dropdown', event.detail === 0 ? gear : launcher);
  });
  switchView.addEventListener('click', () => {
    if (settings.hidden) openSettings();
    else show('dropdown', gear);
  });
  root.addEventListener('click', event => {
    const button = event.target.closest('button');
    if (button === gear || button?.hasAttribute('data-open-settings')) {
      openSettings();
    } else if (button?.hasAttribute('data-reset')) {
      layout.reset();
      revealed = false;
      show('layout');
      instruction.textContent = practice.restored;
    } else if (button?.hasAttribute('data-reveal')) {
      revealed = !revealed;
      if (view === 'context') show('closed', launcher);
      render(revealed ? practice.revealed : practice.resumed);
    } else if (button?.dataset.slot) {
      if (active === button.dataset.slot) show('closed', launcher);
      else show('app', appMenu.querySelector('button'), button.dataset.slot);
    } else if (button?.hasAttribute('data-back')) {
      show('dropdown', gear);
    } else if (!event.target.closest('button, .popup, .window') && view !== 'layout') {
      show('closed', launcher);
    }
  });
  desktop.addEventListener('keydown', event => {
    if (event.key === 'Escape' && !event.defaultPrevented) {
      event.preventDefault();
      show('closed', launcher);
    }
  });
  root.querySelector('[data-fallback-caption]').hidden = true;
  root.querySelector('[data-example-actions]').hidden = false;
  desktop.inert = false;
  layout.open(false);
  render();
  hintAtDragging(root);
  new ResizeObserver(position).observe(desktop);
}

for (const root of document.querySelectorAll('[data-product-example]')) enableExample(root);
