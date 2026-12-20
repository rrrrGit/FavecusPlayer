'use strict';
(function (root) {
  function TreeView(container, data, options = {}) {
    const tree = root.FavecusTree, expanded = options.expanded || new Set(), selected = options.selected || new Set();
    const map = new Map(data.playlists.map(p => [p.id, p])), searchCollapsed = new Set(); let visible = [], arrows = new Map();
    function node(tag, cls, text) { const n = document.createElement(tag); if (cls) n.className = cls; if (text !== undefined) n.textContent = text; return n; }
    function button(label, cls, click) { const b = node('button', cls, label); b.type = 'button'; b.onclick = click; return b; }
    function capture() { for (const input of container.querySelectorAll('input')) input.checked && !input.disabled ? selected.add(input.value) : selected.delete(input.value); }
    function render() {
      const scrollTop = container.scrollTop;
      capture(); for (const id of selected) if (options.disabled?.(id)) selected.delete(id);
      options.onBeforeRender?.();
      container.replaceChildren(); visible = []; arrows = new Map();
      const query = options.query?.trim() || '';
      const entryCountCache = new Map();
      const matchCache = new Map();
      const parentsByChild = options.checkboxes && options.selectChildren ? new Map() : null;
      if (parentsByChild) {
        for (const p of data.playlists) for (const child of p.childIds || []) {
          let list = parentsByChild.get(child);
          if (!list) { list = []; parentsByChild.set(child, list); }
          list.push(p.id);
        }
      }
      const hasMatch = (id, seen = new Set()) => {
        if (matchCache.has(id)) return matchCache.get(id);
        if (seen.has(id)) return false;
        const p = map.get(id); if (!p) return false;
        seen.add(id);
        let ok = !options.hidden?.(id) && tree.Matches(p.name, query);
        if (!ok) for (const child of p.childIds || []) if (hasMatch(child, seen)) { ok = true; break; }
        matchCache.set(id, ok);
        return ok;
      };
      const entryCountOf = id => {
        if (entryCountCache.has(id)) return entryCountCache.get(id);
        const count = tree.Entries(data, id).length;
        entryCountCache.set(id, count);
        return count;
      };
      function visit(id, parentId, depth, path, ancestors = new Set()) {
        const p = map.get(id); if (!p || visible.length >= 2000 || ancestors.has(id)) return;
        const lineage = new Set([...ancestors, id]);
        if (query && !hasMatch(id)) return;
        if (options.hidden?.(id)) { selected.delete(id); for (const child of p.childIds || []) visit(child, id, depth, `${path}/${child}`, lineage); return; }
        visible.push(id);
        const row = node('div', `tree-row${options.activeId === id ? ' selected' : ''}`); row.dataset.playlistId = id; row.dataset.parentId = parentId || ''; row.dataset.path = path; row.style.paddingLeft = `${Math.min(depth * 16, 160)}px`;
        if (query && tree.Matches(p.name, query)) row.classList.add('search-match');
        if (options.checkboxes) {
          const input = node('input'); input.type = 'checkbox'; input.value = id; input.checked = selected.has(id); input.disabled = options.disabled?.(id) || false;
          input.setAttribute('aria-label', `${p.name}を選択`); input.onchange = () => {
            if (input.disabled) { input.checked = false; return; }
            if (options.selectChildren) {
              for (const child of tree.RawWalk(data, [id])) input.checked && !options.disabled?.(child.id) ? selected.add(child.id) : selected.delete(child.id);
              if (!input.checked) {
                const queue = [id], visited = new Set([id]);
                while (queue.length) {
                  const cur = queue.shift();
                  for (const pid of parentsByChild.get(cur) || []) {
                    if (visited.has(pid)) continue;
                    visited.add(pid); selected.delete(pid); queue.push(pid);
                  }
                }
              }
              for (const other of container.querySelectorAll('input')) other.checked = selected.has(other.value);
            } else { input.checked ? selected.add(id) : selected.delete(id); for (const other of container.querySelectorAll('input')) if (other.value === id) other.checked = input.checked; }
            options.onChange?.(selected);
          }; row.append(input);
        } else if (options.onDrop) {
          const handle = button('≡', 'tree-handle', () => {}); handle.draggable = true; handle.title = 'ドラッグで並べ替え'; handle.setAttribute('aria-label', `${p.name}を並べ替え`);
          handle.addEventListener('dragstart', event => { options.drag.value = { id, parentId }; event.dataTransfer.effectAllowed = 'move'; event.dataTransfer.setData('text/plain', id); row.classList.add('dragging'); });
          handle.addEventListener('dragend', () => { options.drag.value = null; clearMarks(); });
          handle.addEventListener('keydown', async event => {
            if (!event.altKey || !['ArrowUp', 'ArrowDown'].includes(event.key)) return; event.preventDefault();
            const siblings = parentId ? map.get(parentId).childIds : tree.Roots(data), at = siblings.indexOf(id), target = siblings[at + (event.key === 'ArrowUp' ? -1 : 1)];
            if (target) {
              await options.onDrop({ id, parentId }, target, event.key === 'ArrowUp' ? 'before' : 'after', parentId);
              const restored = [...container.querySelectorAll('.tree-row')].find(row => row.dataset.playlistId === id && row.dataset.parentId === (parentId || ''));
              restored?.querySelector('.tree-handle')?.focus?.({ preventScroll: true });
            }
          }); row.append(handle);
        }
        const name = button(p.name, 'tree-name', () => options.onSelect?.(id)); name.title = p.name;
        if (options.checkboxes) { name.disabled = row.querySelector('input').disabled; name.onclick = () => { const input = row.querySelector('input'); if (input.disabled) return; input.checked = !input.checked; input.onchange(); }; }
        if (options.decorateThumb) {
          const thumb = node('img', 'picker-thumb'); thumb.src = 'music.png'; thumb.alt = ''; thumb.draggable = false;
          options.decorateThumb(thumb, id);
          row.append(thumb);
        }
        row.append(name);
        if (name.disabled) row.append(node('span', 'selection-unavailable', '選択不可'));
        row.append(node('span', 'count', options.count ? options.count(p) : entryCountOf(id)));
        const children = tree.Ordered(data, p.childIds || []), open = query ? !searchCollapsed.has(path) : expanded.has(path), arrow = button(open ? '⌄' : '›', 'tree-expand', () => {
          if (query) open ? searchCollapsed.add(path) : searchCollapsed.delete(path);
          else open ? expanded.delete(path) : expanded.add(path);
          render(); arrows.get(path)?.focus?.({ preventScroll: true });
        });
        arrow.disabled = !children.length; arrow.setAttribute('aria-label', `${p.name}の子プレイリストを${open ? '閉じる' : '開く'}`); arrow.setAttribute('aria-expanded', String(open)); row.append(arrow); arrows.set(path, arrow);
        if (options.onDrop) {
          const zone = event => { const bounds = row.getBoundingClientRect(), ratio = (event.clientY - bounds.top) / bounds.height; return ratio < .25 ? 'before' : ratio > .75 ? 'after' : 'child'; };
          row.addEventListener('dragover', event => {
            const dragged = options.drag.value; if (!dragged || dragged.id === id) return;
            const mode = zone(event); if (mode !== 'child' && dragged.parentId !== parentId) return;
            if (mode === 'child' && !tree.CanParent(data, dragged.id, id)) return;
            event.preventDefault(); clearMarks(); row.classList.add(`drop-${mode}`);
            const bounds = container.getBoundingClientRect(); if (event.clientY < bounds.top + 30) container.scrollTop -= 12; if (event.clientY > bounds.bottom - 30) container.scrollTop += 12;
          });
          row.addEventListener('drop', event => { const dragged = options.drag.value; if (!dragged || dragged.id === id) return; const mode = zone(event); if (mode !== 'child' && dragged.parentId !== parentId) return; event.preventDefault(); options.drag.value = null; clearMarks(); options.onDrop(dragged, id, mode, parentId); });
        }
        rows.push(row);
        if (open) for (const child of children) visit(child, id, depth + 1, `${path}/${child}`, lineage);
      }
      const rows = [];
      for (const id of tree.Ordered(data, tree.Roots(data))) visit(id, null, 0, id);
      if (rows.length) container.append(...rows);
      container.scrollTop = scrollTop;
    }
    function clearMarks() { for (const row of container.querySelectorAll('.tree-row')) row.classList.remove('drop-before', 'drop-after', 'drop-child', 'dragging'); }
    render();
    return { selected, render, get: () => { capture(); return data.playlists.filter(p => selected.has(p.id) && !options.hidden?.(p.id) && !options.disabled?.(p.id)).map(p => p.id); } };
  }
  root.FavecusTreeView = TreeView;
})(globalThis);
