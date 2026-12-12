import { originalItems } from './capture-stage.mjs';

export function initialLayout() {
  return { menu: [], dropdown: [...originalItems], hidden: [] };
}

function groupOf(layout, id) {
  return Object.keys(layout).find(group => layout[group].includes(id));
}

// As in PreviewDropTarget, compare the pointer to the center of each
// remaining icon, in reading order. The dropdown can wrap over several rows.
export function insertionTarget(items, x, y) {
  return items.find(({ top, bottom, left, width }) =>
    y < top || (y <= bottom && x < left + width / 2)
  )?.id ?? null;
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
  const title = root.querySelector('[data-practice-title]');
  const status = root.querySelector('[data-practice-status]');
  const capacity = root.querySelector('[data-capacity]');
  const rows = new Map([...root.querySelectorAll('[data-practice-group]')]
    .map(row => [row.dataset.practiceGroup, row]));
  const buttons = new Map([...root.querySelectorAll('[data-practice-item]')]
    .map(button => [button.dataset.practiceItem, button]));
  let layout = initialLayout();
  let selected = null;
  let dragging = null;
  let rowCapacity = Number(capacity.defaultValue);

  function setCapacity(value) {
    rowCapacity = value;
    root.style.setProperty('--capacity', value);
    onChange();
  }

  capacity.addEventListener('input', () => {
    if (capacity.value && capacity.validity.valid) setCapacity(capacity.valueAsNumber);
  });
  capacity.addEventListener('change', () => { capacity.value = rowCapacity; });

  function renderLayout() {
    rows.forEach((row, group) => {
      row.querySelector('[data-practice-icons]').replaceChildren(...layout[group].map(id => buttons.get(id)));
    });
    rows.get('dropdown').style.setProperty('--items', layout.dropdown.length + 1);
  }

  function select(id) {
    selected = id;
    buttons.forEach((button, key) => button.setAttribute('aria-pressed', String(key === id)));
    rows.forEach((row, key) => row.toggleAttribute('data-destination', !!id && !layout[key].includes(id)));
    status.textContent = id ? labels.selected.replace('{item}', labels.names[id]) : labels.help;
  }

  function move(id, destination, before = null) {
    const next = moveItem(layout, id, destination, before);
    if (next === layout) return;
    layout = next;
    select(null);
    renderLayout();
    buttons.get(id).focus({ preventScroll: true });
    status.textContent = labels.moved.replace('{item}', labels.names[id])
      .replace('{group}', rows.get(destination).getAttribute('aria-label'));
    onChange();
  }

  root.addEventListener('click', event => {
    const id = event.target.closest('[data-practice-item]')?.dataset.practiceItem;
    const destination = event.target.closest('[data-destination]')?.dataset.practiceGroup;
    if (id) select(id === selected ? null : id);
    else if (selected && destination) move(selected, destination);
    else if (event.target.closest('[data-practice-done]')) onDone();
  });

  function dragEnd() {
    if (!dragging) return;
    dragging.ghost?.remove();
    dragging.button.removeAttribute('data-dragging');
    if (dragging.button.hasPointerCapture(dragging.pointerId)) dragging.button.releasePointerCapture(dragging.pointerId);
    dragging = null;
    rows.forEach(row => row.removeAttribute('data-drop-target'));
    buttons.forEach(button => button.removeAttribute('data-before'));
  }

  // Pointer capture keeps a drag local to the demo on touch and desktop.
  root.addEventListener('pointerdown', event => {
    const button = event.target.closest('[data-practice-item]');
    if (!button || event.button !== 0 || !event.isPrimary || dragging) return;
    button.setPointerCapture(event.pointerId);
    dragging = { button, pointerId: event.pointerId, x: event.clientX, y: event.clientY };
  });
  root.addEventListener('pointermove', event => {
    if (dragging?.pointerId !== event.pointerId) return;
    const { button, x, y } = dragging;
    if (!dragging.ghost) {
      if (Math.hypot(event.clientX - x, event.clientY - y) < 5) return;
      if (selected) select(null);
      dragging.ghost = button.firstElementChild.cloneNode(true);
      dragging.ghost.classList.add('drag-ghost');
      root.append(dragging.ghost);
      button.setAttribute('data-dragging', '');
    }
    const bounds = root.getBoundingClientRect();
    dragging.ghost.style.left = (event.clientX - bounds.left) + 'px';
    dragging.ghost.style.top = (event.clientY - bounds.top) + 'px';
    const target = document.elementFromPoint(event.clientX, event.clientY);
    const zone = target?.closest('[data-practice-group]');
    const candidates = [...zone?.querySelectorAll('[data-practice-item]:not([data-dragging])') ?? []];
    const before = insertionTarget(candidates.map(item => {
      const { top, bottom, left, width } = item.getBoundingClientRect();
      return { id: item.dataset.practiceItem, top, bottom, left, width };
    }), event.clientX, event.clientY);
    rows.forEach(row => row.toggleAttribute('data-drop-target', row === zone));
    buttons.forEach((item, id) => item.toggleAttribute('data-before', id === before));
    dragging.zone = zone?.dataset.practiceGroup;
    dragging.before = before;
  });
  root.addEventListener('pointerup', event => {
    if (dragging?.pointerId !== event.pointerId) return;
    const { ghost, button, zone, before } = dragging;
    dragEnd();
    if (!ghost) return;
    // A drop can dispatch a synthetic click, which would select the icon again.
    button.addEventListener('click', suppressClick, { once: true });
    setTimeout(() => button.removeEventListener('click', suppressClick), 0);
    if (zone) move(button.dataset.practiceItem, zone, before);
  });
  function suppressClick(event) { event.stopPropagation(); }
  root.addEventListener('pointercancel', dragEnd);
  root.addEventListener('lostpointercapture', dragEnd);

  root.addEventListener('keydown', event => {
    if (event.key === 'Escape') {
      event.preventDefault();
      if (dragging) dragEnd();
      else if (selected) select(null);
      else onDone();
      return;
    }

    const id = event.target.dataset.practiceItem;
    if (!id || dragging || !event.key.startsWith('Arrow')) return;
    event.preventDefault();
    const group = groupOf(layout, id);
    if (event.key === 'ArrowUp' || event.key === 'ArrowDown') {
      const groups = [...rows.keys()];
      const destination = groups[groups.indexOf(group) + (event.key === 'ArrowUp' ? -1 : 1)];
      if (destination) move(id, destination);
    } else {
      const order = layout[group];
      const index = order.indexOf(id);
      if (event.key === 'ArrowLeft' && index > 0) move(id, group, order[index - 1]);
      if (event.key === 'ArrowRight') move(id, group, order[index + 2]);
    }
    buttons.get(id).scrollIntoView({ block: 'nearest', inline: 'nearest' });
  });

  return {
    open() {
      root.hidden = false;
      title.focus({ preventScroll: true });
    },
    close() {
      dragEnd();
      select(null);
      root.hidden = true;
    },
    get items() { return layout; },
    get capacity() { return rowCapacity; },
    reset() {
      dragEnd();
      select(null);
      layout = initialLayout();
      capacity.value = capacity.defaultValue;
      rowCapacity = Number(capacity.value);
      root.style.removeProperty('--capacity');
      renderLayout();
    },
  };
}
