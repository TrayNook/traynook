import { columnsFor, positionPanel, visibleApps } from './capture-stage.mjs';
import { setupPractice } from './practice-layout.mjs';

function enableExample(root) {
  const desktop = root.querySelector('[data-desktop]');
  const activeApp = root.querySelector('[data-active-app]');
  const launcher = root.querySelector('[data-tray-toggle]');
  const menu = root.querySelector('[data-menu-apps]');
  const dropdown = root.querySelector('#capture-slots');
  const grid = dropdown.querySelector('[data-drop-icons]');
  const gear = grid.querySelector('[data-slot="settings"]');
  const apps = new Map([...grid.querySelectorAll('[data-slot]:not([data-slot="settings"])')]
    .map(button => [button.dataset.slot, button]));
  const appMenu = root.querySelector('[data-app-menu]');
  const trayMenu = root.querySelector('[data-tray-menu]');
  const instruction = root.querySelector('[data-instruction]');
  const settings = root.querySelector('[data-layout-practice]');
  const tryDemo = document.querySelector('[data-try-demo]');
  const labels = JSON.parse(root.dataset.messages);
  const practice = JSON.parse(root.dataset.practiceLabels);
  let view = 'dropdown';
  let active = null;

  const layout = setupPractice(settings, practice, {
    onChange: render,
    onDone() { show('dropdown', gear); },
  });

  function position() {
    const panel = desktop.querySelector('.popover:not([hidden])');
    if (!panel) return;
    if (view === 'dropdown') {
      const width = desktop.clientWidth - 16 - 2 * parseFloat(getComputedStyle(dropdown).paddingLeft);
      const columns = columnsFor(layout.items.dropdown.length, layout.capacity, width, gear.offsetWidth);
      grid.style.setProperty('--columns', columns);
    }
    const anchor = active ? menu.querySelector(`[data-slot="${active}"]`) : launcher;
    const rect = anchor.getBoundingClientRect();
    const center = rect.left - desktop.getBoundingClientRect().left + rect.width / 2;
    const { left, arrow } = positionPanel(center, panel.offsetWidth, desktop.clientWidth);
    panel.style.left = `${left}px`;
    panel.style.setProperty('--arrow', `${arrow}px`);
  }

  function render() {
    const items = layout.items;
    const open = view === 'dropdown';
    const visible = visibleApps(items, active);
    activeApp.textContent = view === 'closed' ? 'Finder' : 'TrayNook';
    desktop.dataset.count = visible.length;
    menu.replaceChildren(...visible.map(id => apps.get(id).cloneNode(true)));
    menu.querySelector(`[data-slot="${active}"]`)?.setAttribute('aria-expanded', 'true');
    launcher.setAttribute('aria-expanded', String(open));
    dropdown.hidden = !open;
    trayMenu.hidden = view !== 'context';
    appMenu.hidden = view !== 'app';
    if (open) {
      grid.replaceChildren(gear, ...items.dropdown.map(id => apps.get(id)));
      dropdown.querySelector('[data-empty]').hidden = items.dropdown.length !== 0;
    }
    if (active) appMenu.querySelector('[data-app-name]').textContent = practice.names[active];
    const hints = {
      dropdown: items.dropdown.length ? labels.open : labels.arrange,
      closed: labels.closed,
      app: labels.return, context: labels.context,
      layout: practice.live,
    };
    instruction.textContent = hints[view];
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
  desktop.addEventListener('click', event => {
    const button = event.target.closest('button');
    if (button === gear || button?.hasAttribute('data-open-settings')) {
      openSettings();
    } else if (button?.dataset.slot) {
      if (active === button.dataset.slot) show('closed', launcher);
      else show('app', appMenu.querySelector('button'), button.dataset.slot);
    } else if (button?.hasAttribute('data-back')) {
      show('dropdown', gear);
    } else if (!event.target.closest('button, .popover, .practice') && view !== 'layout') {
      show('closed', launcher);
    }
  });
  desktop.addEventListener('keydown', event => {
    if (event.key === 'Escape' && !event.defaultPrevented) {
      event.preventDefault();
      show('closed', launcher);
    }
  });
  root.querySelector('[data-reset]').addEventListener('click', () => {
    layout.reset();
    show('dropdown', launcher);
    instruction.textContent = practice.restored;
  });
  tryDemo.addEventListener('click', openSettings);

  root.querySelector('[data-fallback-caption]').hidden = true;
  root.querySelector('[data-example-actions]').hidden = false;
  tryDemo.hidden = false;
  desktop.inert = false;
  new ResizeObserver(position).observe(desktop);
  render();
}

for (const root of document.querySelectorAll('[data-product-example]')) enableExample(root);
