'use strict';
// 画面（app.js）を、読み込み順に分けたもの：独自のポップアップ（編集・選択・メニュー）。押したボタンのすぐ下に、1つだけ開く。
// 動画はDOMより前面の別の層にあるため、開いている間は SendBounds() の visible から外して隠す。閉じる経路：外側を押す・Esc・フォーカスの喪失・画面の大きさの変更・OpenModal。
let popup = null, lastRect = null; // popup：{ box, anchor, at, avoid, rect, repaint, onClose }。lastRect：直前に閉じたものを開いた位置
// 入力の途中で閉じたときは、先に入力欄から離れて change を起こし、書き換えた名前を保存する（discard＝Esc では、変えずに閉じる）。
function ClosePopup(restoreFocus = false, discard = false) {
  if (!popup) return;
  const { box, anchor, onClose } = popup, active = document.activeElement; lastRect = popup.rect || lastRect; popup = null;
  if (box.contains(active)) { if (discard) active.onchange = null; active.blur(); }
  box.remove(); anchor?.setAttribute?.('aria-expanded', 'false');
  onClose?.(); SendBounds();
  if (restoreFocus) anchor?.focus?.({ preventScroll: true });
}
// ほかのメニューも含めて、開いているものをすべて閉じる。
function CloseMenus() { ClosePopup(); CloseCrumbPopup(); }
// build(box) で中身を作る。同じボタンをもう一度押すと閉じる。at を渡すと、その位置（右クリックなど）に開く。
function OpenPopup(anchor, label, build, { className = '', at = null, avoid = null, onClose = null, role = 'dialog' } = {}) {
  const again = popup?.anchor === anchor && !at && !popup.at;
  CloseMenus(); if (again) return null;
  const box = Element('div', `popup ${className}`.trim()); box.setAttribute('role', role); box.setAttribute('aria-label', label);
  // 中身を作り直しても、キーボードの位置は同じ部品に残す。
  const part = node => `${node.tagName}:${node.getAttribute('aria-label') || node.closest('label')?.textContent || node.textContent}`;
  const repaint = () => {
    const active = document.activeElement, held = active && box.contains(active) ? part(active) : null;
    const sel = held && typeof active.selectionStart === 'number' ? [active.selectionStart, active.selectionEnd] : null;
    box.replaceChildren(); build(box); PlacePopup();
    const restored = held ? [...box.querySelectorAll('input,button')].find(node => part(node) === held) : null;
    restored?.focus({ preventScroll: true });
    if (restored && sel) try { restored.setSelectionRange?.(sel[0], sel[1]); } catch {}
  };
  popup = { box, anchor, at, avoid, repaint, onClose };
  (anchor?.closest?.('dialog[open]') || document.body).append(box);
  build(box); PlacePopup(); anchor?.setAttribute?.('aria-expanded', 'true');
  (box.querySelector('[autofocus]') || box.querySelector('[aria-checked=true]') || box.querySelector('.popup-item:not(:disabled)') || box.querySelector('input,button:not(:disabled):not(.tip)'))?.focus?.({ preventScroll: true });
  return box;
}
function PlacePopup() {
  if (!popup) return;
  const { box, anchor, at, avoid } = popup, vw = window.innerWidth, vh = window.innerHeight;
  // 一覧が作り直されて、押したボタンが無くなっても、開いた位置のままにする。続けて開いたものは、直前のものと同じ位置に出す。
  if (!popup.rect || anchor?.isConnected) popup.rect = at ? { left: at.x, right: at.x, top: at.y, bottom: at.y - 6 } : anchor.isConnected === false && lastRect ? lastRect : anchor.getBoundingClientRect();
  const a = popup.rect;
  box.style.maxHeight = `${vh - 16}px`;
  const r = box.getBoundingClientRect(), below = vh - a.bottom - 14, above = a.top - 14;
  let top = a.bottom + 6;
  if (r.height > below) { if (above > below && !at) { box.style.maxHeight = `${Math.min(r.height, above)}px`; top = a.top - 6 - Math.min(r.height, above); } else top = Math.max(8, vh - r.height - 8); }
  box.style.top = `${Math.max(8, top)}px`;
  // avoid（動画の枠）があるときは、その右の外側に置く。動画を隠さずに済む。
  box.style.left = `${Math.max(8, Math.min(avoid ? avoid.getBoundingClientRect().right + 2 : a.left, vw - r.width - 8))}px`;
  SendBounds();
}
function Icon(name) { const span = Element('span', 'icon'); span.innerHTML = `<svg aria-hidden="true"><use href="icons.svg#${name}"/></svg>`; return span; }
// 項目：[表示, 実行, { icon, danger, disabled, checked, keep }]。null は区切り。
function PopupItems(box, items) {
  for (const item of items) {
    if (!item) { box.append(Element('div', 'popup-gap')); continue; }
    const [label, run, o = {}] = item;
    const button = Button('', `popup-item${o.danger ? ' danger' : ''}`, async () => { if (!o.keep) ClosePopup(true); await run(); }, label);
    if (o.icon) button.append(Icon(o.icon));
    button.append(Element('span', 'popup-item-label', label));
    if (o.checked !== undefined) { button.setAttribute('role', 'menuitemradio'); button.setAttribute('aria-checked', String(!!o.checked)); button.append(o.checked ? Icon('check') : Element('span', 'icon')); }
    button.disabled = !!o.disabled; box.append(button);
  }
}
const OpenMenu = (anchor, label, items, options = {}) => OpenPopup(anchor, label, box => PopupItems(box, items), { role: 'menu', ...options });
// 直接えらぶ選択肢（1つずつ離れたボタン）。押すとすぐに反映し、保存できなかったときは元の選択へ戻す（pick は、失敗を throw で返す）。
function Chips(label, options, value, pick) {
  const group = Element('div', 'chips'), chips = new Map(); group.setAttribute('role', 'group'); group.setAttribute('aria-label', label);
  const show = id => { value = id; for (const [key, chip] of chips) chip.setAttribute('aria-pressed', String(key === id)); };
  for (const [id, text] of options) {
    const chip = Button(text, 'chip', async () => { const before = value; show(id); try { await pick(id); } catch (error) { if (value === id) show(before); throw error; } }, text);
    chips.set(id, chip); group.append(chip);
  }
  show(value); return group;
}
function PopupField(box, label, ...nodes) { const row = Element('div', 'popup-field'); row.append(Element('span', 'popup-field-label', label), ...nodes); box.append(row); return row; }
// 行のどこを押しても切り替わるように、スイッチを「?」より前に置く（labelは、中の最初の部品を動かす）。見た目の右端への配置は style.css の order。
// 保存できなかったときは、元へ戻す（change は、失敗を throw で返す）。
function Switch(label, checked, change, tip = '') {
  const row = Element('label', 'set-row'), input = Element('input', 'switch'); input.type = 'checkbox'; input.checked = !!checked; input.onchange = () => Run(async () => { const next = input.checked; try { await change(next); } catch (error) { if (input.checked === next) input.checked = !next; throw error; } });
  row.append(input, Element('span', 'set-label', label)); if (tip) row.append(TipButton(tip)); return row;
}
// 取り消せない操作は、押したボタンのすぐ下で、何が起きるかを確かめてから行う。
function Confirm(anchor, message, label, run) {
  OpenPopup(anchor, label, box => {
    box.append(Element('p', 'popup-text', message));
    const actions = Element('div', 'popup-actions');
    actions.append(Button('キャンセル', 'button secondary', () => ClosePopup(true)), Button(label, 'button secondary danger', async () => { ClosePopup(true); await run(); }));
    box.append(actions);
  }, { className: 'popup-confirm' });
}
function TipButton(text) {
  const tip = Element('button', 'tip', '?'); tip.type = 'button'; tip.title = text; tip.setAttribute('aria-label', text);
  tip.onclick = event => {
    event.preventDefault(); event.stopPropagation();
    // ポップアップの中では、別のポップアップを重ねず、その行のすぐ下に説明を出す。
    if (popup?.box.contains(tip)) { const row = tip.closest('.set-row,.popup-field'), note = row.nextElementSibling; if (note?.matches('.popup-note')) note.remove(); else row.after(Element('p', 'popup-note', text)); PlacePopup(); return; }
    OpenPopup(tip, '説明', box => box.append(Element('p', 'popup-text', text)), { className: 'popup-tip', role: 'tooltip' });
  };
  return tip;
}
// 標準の選択欄（select）を、独自のポップアップで選ぶボタンに置き換える。値の読み書きは、元の select のまま行える。
const selectValue = typeof HTMLSelectElement === 'undefined' ? null : Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value');
function DressSelects(root) {
  for (const select of root.querySelectorAll?.('select:not([data-dressed])') || []) {
    select.dataset.dressed = '1';
    const label = select.getAttribute('aria-label') || select.closest('label,.set-row')?.querySelector('.set-label')?.textContent || select.closest('label')?.firstChild?.textContent?.trim() || '選択';
    const text = Element('span', 'pick-text'), button = Button('', 'pick', () => OpenMenu(button, label, [...select.options].map(option => [option.textContent, () => {
      if (option.value === select.value) return;
      select.value = option.value; select.dispatchEvent(new Event('change', { bubbles: true }));
    }, { checked: option.value === select.value }]), { className: 'popup-pick' }), label);
    button.append(text, Icon('down')); button.setAttribute('aria-haspopup', 'menu');
    const paint = () => { text.textContent = select.selectedOptions[0]?.textContent || ''; button.disabled = select.disabled; button.classList.toggle('hidden', select.classList.contains('hidden')); button.setAttribute('aria-label', `${label}：${text.textContent}`); };
    Object.defineProperty(select, 'value', { configurable: true, get() { return selectValue.get.call(this); }, set(value) { selectValue.set.call(this, value); paint(); } });
    new MutationObserver(paint).observe(select, { attributes: true, attributeFilter: ['disabled', 'class'], childList: true, subtree: true });
    select.after(button); paint();
  }
}
document.addEventListener('pointerdown', event => { if (popup && !popup.box.contains(event.target) && (popup.at || !popup.anchor?.contains?.(event.target))) ClosePopup(); }, true);
document.addEventListener('keydown', event => {
  if (!popup || event.isComposing) return;
  if (event.key === 'Escape') { event.preventDefault(); event.stopImmediatePropagation(); ClosePopup(true, true); return; }
  if (!['ArrowDown', 'ArrowUp'].includes(event.key) || event.target?.matches?.('input[type=range],textarea')) return;
  const items = [...popup.box.querySelectorAll('.popup-item:not(:disabled)')]; if (!items.length) return;
  event.preventDefault(); const at = items.indexOf(document.activeElement);
  items[event.key === 'ArrowDown' ? (at + 1) % items.length : at > 0 ? at - 1 : items.length - 1].focus();
}, true);
// 開いているポップアップが、動画の枠に重なっているか（重なるときだけ、動画を隠す）。
function PopupCovers(slot) {
  const box = popup?.box || crumbPopup; if (!box) return false;
  const r = box.getBoundingClientRect(); return !!$('modal').open || !(r.right <= slot.x || r.left >= slot.x + slot.width || r.bottom <= slot.y || r.top >= slot.y + slot.height);
}
