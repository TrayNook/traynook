export function initialLayout() {
  return { menu: ['spotify'], dropdown: ['plane', 'discord', 'pink'], hidden: ['blue', 'cloud'] };
}

function groupOf(layout, id) {
  return Object.keys(layout).find(group => layout[group].includes(id));
}

// PreviewDropTarget uses only the vertical midpoint of each remaining row.
export function insertionTarget(items, y) {
  return items.find(({ top, bottom }) => y < (top + bottom) / 2)?.id ?? null;
}

export function moveItem(layout, id, destination, before = null) {
  const source = groupOf(layout, id);
  if (!source || !Object.hasOwn(layout, destination) || before === id) return layout;
  const items = layout[destination].filter(item => item !== id);
  const at = before === null ? items.length : items.indexOf(before);
  if (at < 0 || (source === destination && layout[source].indexOf(id) === at)) return layout;

  items.splice(at, 0, id);
  return { ...layout, [source]: layout[source].filter(item => item !== id), [destination]: items };
}

export function setupPractice(root, labels, { onChange, onDone }) {
  const find = selector => root.querySelector(selector);
  const title = find('[data-practice-title]');
  const capacity = find('[data-capacity]');
  const details = find('[data-details]');
  const glyphs = find('[data-glyphs]');
  const list = find('.list');
  const more = find('#more');
  const options = find('#options');
  const sections = new Map([...list.querySelectorAll('[data-practice-group]')]
    .map(section => [section.dataset.practiceGroup, section]));
  const rows = new Map([...list.querySelectorAll('[data-id]')].map(row => [row.dataset.id, row]));
  const past = [], future = [];
  let layout = initialLayout();
  let selected = null;
  let dragging = null;
  let page = 'layout';

  // Measure the content independently of the animated frame, as in SettingsWindowSize.
  new ResizeObserver(([entry]) => {
    const height = entry.contentRect.height;
    root.style.height = height ? `${height}px` : '';
  }).observe(find('.window-content'));

  function select(id) {
    selected = id;
    rows.forEach((row, key) => {
      row.classList.toggle('selected', key === id);
      row.querySelector('button').setAttribute('aria-pressed', String(key === id));
    });
    sections.forEach((section, group) => {
      section.querySelector('.keys').hidden = !layout[group].includes(id);
    });
  }

  function renderLayout() {
    find('[data-protected]').hidden = !details.checked;
    sections.forEach((section, group) => {
      const ids = layout[group].filter(id => id !== 'cloud' || details.checked);
      const count = ids.length + Number(details.checked && group === 'menu');
      section.querySelector('.count').textContent = count;
      section.querySelector('.empty').hidden = count !== 0;
      section.querySelector('[data-rows]').replaceChildren(...ids.map(id => {
        const row = rows.get(id);
        row.hidden = false;
        row.querySelector('select').value = group;
        return row;
      }));
    });
    find('[data-undo]').hidden = !past.length;
    find('[data-redo]').hidden = !future.length;
    find('[data-move-all]').disabled = !layout.hidden.length && !layout.dropdown.length;
    select(rows.get(selected)?.isConnected ? selected : null);
  }

  function commit(next, message, id = null, control = 'button') {
    if (next === layout) return;
    past.push(layout);
    future.length = 0;
    layout = next;
    selected = id;
    renderLayout();
    if (id) {
      rows.get(id).querySelector(control).focus({ preventScroll: true });
      rows.get(id).scrollIntoView({ block: 'nearest' });
    }
    onChange(message);
  }

  function move(id, destination, before = null, control) {
    const message = layout[destination].includes(id) ? labels.reordered : labels.moved;
    commit(moveItem(layout, id, destination, before), message.replace('{item}', labels.names[id])
      .replace('{group}', sections.get(destination).getAttribute('aria-label')), id, control);
  }

  function historyStep(from, to, message) {
    if (!from.length) return;
    to.push(layout);
    layout = from.pop();
    selected = null;
    renderLayout();
    onChange(message);
  }

  function setPermission(granted) {
    find('[data-access]').textContent = granted ? 'Granted' : 'Not granted';
    find('[data-grant]').textContent = granted ? 'Revoke simulated access' : 'Grant Screen Recording…';
    find('[data-review]').hidden = granted;
    glyphs.disabled = !granted;
    if (!granted) glyphs.checked = false;
  }

  function showOptions(open) {
    options.hidden = !open;
    more.setAttribute('aria-expanded', String(open));
  }

  function showPage(name) {
    page = name;
    showOptions(false);
    for (const panel of root.querySelectorAll('[data-panel]')) panel.hidden = panel.dataset.panel !== name;
    for (const tab of root.querySelectorAll('nav button')) tab.setAttribute('aria-pressed', String(tab.dataset.page === name));
  }

  // Updating the caption on blur can move View dropdown between pointerdown and click.
  capacity.addEventListener('input', () => {
    if (capacity.value && capacity.validity.valid) onChange(labels.spacing);
  });
  capacity.addEventListener('change', () => {
    capacity.value = Math.min(30, Math.max(1, Math.round(Number(capacity.value) || 1)));
  });
  find('[data-grant]').onclick = () => setPermission(glyphs.disabled);
  find('[data-zoom]').onclick = () => root.classList.toggle('large');
  find('[data-undo]').onclick = () => historyStep(past, future, labels.undone);
  find('[data-redo]').onclick = () => historyStep(future, past, labels.redone);
  find('[data-move-all]').onclick = () => commit({ menu: Object.values(layout).flat(), dropdown: [], hidden: [] }, labels.all);
  find('[data-forget]').onclick = () => {
    const group = groupOf(layout, 'cloud');
    commit({ ...layout, [group]: layout[group].filter(id => id !== 'cloud') }, labels.forgot);
  };
  details.onchange = () => {
    renderLayout();
    if (!details.checked) list.scrollTop = 0;
    onChange(details.checked ? labels.details : labels.running);
  };
  list.onchange = event => {
    if (!event.target.matches('select')) return;
    const destination = event.target.value;
    // SavedLayout.place inserts at the beginning of Menu Bar.
    move(event.target.closest('[data-id]').dataset.id, destination,
      destination === 'menu' ? layout.menu[0] : null, 'select');
  };
  root.addEventListener('click', event => {
    const button = event.target.closest('button');
    if (button === more) return showOptions(options.hidden);
    showOptions(false);
    if (button?.hasAttribute('data-close')) return onDone();
    if (button?.dataset.page) {
      showPage(button.dataset.page);
      if (button.closest('[hidden]')) find('nav [aria-pressed=true]').focus({ preventScroll: true });
      onChange();
    }
    const id = button?.dataset.practiceItem;
    if (id) {
      select(id === selected ? null : id);
      onChange(selected ? labels.selected : null);
    }
  });

  function dragEnd() {
    if (!dragging) return;
    const { ghost, button, pointerId } = dragging;
    dragging = null;
    ghost?.remove();
    if (button.hasPointerCapture(pointerId)) button.releasePointerCapture(pointerId);
    sections.forEach(section => section.classList.remove('target'));
    rows.forEach(row => row.classList.remove('before', 'dragged'));
  }

  list.addEventListener('pointerdown', event => {
    const button = event.target.closest('[data-practice-item]');
    if (!button || event.button !== 0 || !event.isPrimary || dragging) return;
    button.setPointerCapture(event.pointerId);
    dragging = { button, pointerId: event.pointerId, x: event.clientX, y: event.clientY };
  });
  list.addEventListener('pointermove', event => {
    if (dragging?.pointerId !== event.pointerId) return;
    const { button, x, y } = dragging;
    if (!dragging.ghost) {
      if (Math.hypot(event.clientX - x, event.clientY - y) < 4) return;
      select(null);
      const ghost = document.createElement('div');
      ghost.className = 'ghost';
      ghost.append(button.querySelector('.app-icon').cloneNode(), labels.names[button.dataset.practiceItem]);
      root.append(ghost);
      dragging.ghost = ghost;
      button.closest('.row').classList.add('dragged');
    }
    dragging.ghost.style.left = event.clientX + 'px';
    dragging.ghost.style.top = event.clientY + 'px';
    const bounds = list.getBoundingClientRect();
    if (event.clientY < bounds.top + 20) list.scrollTop -= 10;
    if (event.clientY > bounds.bottom - 20) list.scrollTop += 10;
    const zone = document.elementFromPoint(event.clientX, event.clientY)?.closest('[data-practice-group]');
    const candidates = [...zone?.querySelectorAll('[data-id]:not(.dragged)') ?? []];
    const before = insertionTarget(candidates.map(row => {
      const { top, bottom } = row.getBoundingClientRect();
      return { id: row.dataset.id, top, bottom };
    }), event.clientY);
    sections.forEach(section => section.classList.toggle('target', section === zone));
    rows.forEach((row, id) => row.classList.toggle('before', id === before));
    dragging.zone = zone?.dataset.practiceGroup;
    dragging.before = before;
  });
  list.addEventListener('pointerup', event => {
    if (dragging?.pointerId !== event.pointerId) return;
    const { ghost, button, zone, before } = dragging;
    dragEnd();
    if (!ghost) return;
    // A drop can dispatch a synthetic click, which would deselect the row.
    const suppress = event => event.stopPropagation();
    button.addEventListener('click', suppress, { once: true });
    setTimeout(() => button.removeEventListener('click', suppress), 0);
    if (zone) move(button.dataset.practiceItem, zone, before);
  });
  list.addEventListener('pointercancel', dragEnd);
  list.addEventListener('lostpointercapture', dragEnd);

  root.addEventListener('keydown', event => {
    if (event.key === 'Escape') {
      event.preventDefault();
      if (dragging) dragEnd();
      else if (!options.hidden) { showOptions(false); more.focus(); }
      else if (selected) { select(null); onChange(); }
      else onDone();
      return;
    }
    if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'z' && page === 'layout') {
      event.preventDefault();
      find(event.shiftKey ? '[data-redo]' : '[data-undo]').click();
      return;
    }
    const id = event.target.dataset.practiceItem;
    if (!id || dragging || !event.key.startsWith('Arrow')) return;
    event.preventDefault();
    const group = groupOf(layout, id);
    const groups = [...sections.keys()];
    if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
      const destination = groups[groups.indexOf(group) + (event.key === 'ArrowLeft' ? -1 : 1)];
      if (destination) move(id, destination);
    } else {
      const order = layout[group].filter(key => rows.get(key).isConnected);
      const index = order.indexOf(id);
      if (event.key === 'ArrowUp' && index > 0) move(id, group, order[index - 1]);
      if (event.key === 'ArrowDown' && index < order.length - 1) move(id, group, order[index + 2]);
    }
  });

  return {
    open(focus = true) {
      root.hidden = false;
      showPage('layout');
      renderLayout();
      if (focus) title.focus({ preventScroll: true });
    },
    close() {
      dragEnd();
      select(null);
      showOptions(false);
      root.hidden = true;
    },
    get items() {
      return Object.fromEntries(Object.entries(layout).map(([group, ids]) => [group, ids.filter(id => id !== 'cloud')]));
    },
    get hint() {
      if (page !== 'layout') return labels[page];
      return layout.menu.includes('plane') ? labels.alternate : labels.help;
    },
    get capacity() { return Number(capacity.value); },
    get glyphs() { return glyphs.checked; },
    reset() {
      dragEnd();
      select(null);
      layout = initialLayout();
      past.length = future.length = 0;
      details.checked = false;
      find('[data-login]').checked = find('[data-login]').defaultChecked;
      capacity.value = capacity.defaultValue;
      setPermission(false);
      root.classList.remove('large');
      list.scrollTop = 0;
    },
  };
}
