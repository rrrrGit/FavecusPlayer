'use strict';
// 画面の試験用の簡易DOM。親子関係・選択子・id・フォームの値・イベントの伝わり方を、ブラウザーと同じ考え方で再現する。
// 描画はしない（寸法は layout で決めた値を返す）ため、見た目や実機の動きの確認にはならない。違い：tagName は小文字、children は配列。
const VOID = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'source', 'track', 'wbr']);
const ENTITIES = { amp: '&', lt: '<', gt: '>', quot: '"', nbsp: '\u00a0', '#39': "'" };
const Decode = text => text.replace(/&(amp|lt|gt|quot|nbsp|#39);/g, (_all, name) => ENTITIES[name]);
const Camel = name => name.replace(/-([a-z])/g, (_all, letter) => letter.toUpperCase());

function SplitOutside(text, separator) {
  const parts = ['']; let depth = 0, quote = '';
  for (const c of text) {
    if (quote) { if (c === quote) quote = ''; } else if (c === '"' || c === "'") quote = c; else if (c === '(' || c === '[') depth++; else if (c === ')' || c === ']') depth--;
    if (c === separator && !depth && !quote) parts.push(''); else parts[parts.length - 1] += c;
  }
  return parts.map(part => part.trim());
}
const compounds = new Map(), selectors = new Map();
function Compound(text) {
  if (compounds.has(text)) return compounds.get(text);
  const tests = [], pattern = /([a-zA-Z][\w-]*|\*)|#([\w-]+)|\.([\w-]+)|\[([\w-]+)(?:=(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\]|:not\(((?:[^()]|\([^()]*\))*)\)|:([\w-]+)/y;
  while (pattern.lastIndex < text.length) {
    const at = pattern.lastIndex, m = pattern.exec(text); if (!m) throw new Error(`簡易DOMが対応していない選択子です：${text.slice(at)}`);
    const [, tag, id, className, attribute, double, single, bare, not, pseudo] = m;
    if (tag) { if (tag !== '*') tests.push(n => n.tagName === tag.toLowerCase()); }
    else if (id) tests.push(n => n.id === id);
    else if (className) tests.push(n => n.classList.contains(className));
    else if (attribute) { const value = double ?? single ?? bare; tests.push(n => value === undefined ? n.hasAttribute(attribute) : n.getAttribute(attribute) === value); }
    else if (not !== undefined) tests.push(n => !n.matches(not));
    else if (pseudo === 'checked') tests.push(n => n.checked === true);
    else if (pseudo === 'disabled') tests.push(n => n.disabled === true);
    else if (pseudo === 'hover' || pseudo === 'focus') tests.push(n => pseudo === 'focus' && n.ownerDocument.activeElement === n);
    else throw new Error(`簡易DOMが対応していない選択子です：:${pseudo}`);
  }
  const test = n => tests.every(check => check(n)); compounds.set(text, test); return test;
}
function Selector(text) {
  if (selectors.has(text)) return selectors.get(text);
  const chains = SplitOutside(text, ',').map(part => {
    const steps = []; let relation = ' ';
    for (const token of SplitOutside(part.replace(/\s*([>+])\s*(?![^[]*\])/g, ' $1 '), ' ').filter(Boolean)) { if (token === '>' || token === '+') relation = token; else { steps.push({ relation, test: Compound(token) }); relation = ' '; } }
    return steps;
  });
  const match = (node, steps, at) => {
    if (!steps[at].test(node)) return false; if (!at) return true;
    if (steps[at].relation === '+') return !!node.previousElementSibling && match(node.previousElementSibling, steps, at - 1);
    for (let up = node.parentElement; up; up = up.parentElement) { if (match(up, steps, at - 1)) return true; if (steps[at].relation === '>') return false; }
    return false;
  };
  const test = node => chains.some(steps => match(node, steps, steps.length - 1)); selectors.set(text, test); return test;
}

function CreateDom({ html = '<html><head></head><body></body></html>', layout = {} } = {}) {
  const byId = new Map();
  class Event { constructor(type, init = {}) { this.type = type; Object.assign(this, init); } preventDefault() { this.defaultPrevented = true; } stopPropagation() { this.stopped = true; } stopImmediatePropagation() { this.stopped = this.ended = true; } }
  // events.名前(event) で、登録した処理をまとめて呼べる（最後の処理の結果を返すため、await もできる）。
  class Target {
    constructor() { this.events = {}; this.listeners = {}; }
    addEventListener(name, run, options) {
      const list = this.listeners[name] ||= []; list.push({ run, capture: options === true || options?.capture === true });
      this.events[name] ||= event => { let result; for (const item of [...list]) { result = item.run.call(this, event) ?? result; if (event?.ended) break; } return result; };
    }
    removeEventListener(name, run) { const list = this.listeners[name] || [], at = list.findIndex(item => item.run === run); if (at >= 0) list.splice(at, 1); }
    dispatchEvent(event) {
      event.target ||= this; const path = []; for (let node = this; node; node = node.parentNode) path.push(node);
      const call = (node, capture) => {
        event.currentTarget = node;
        for (const item of [...(node.listeners?.[event.type] || [])]) if (item.capture === capture && !event.ended) event.result = item.run.call(node, event) ?? event.result;
        if (!capture && !event.ended && typeof node[`on${event.type}`] === 'function') event.result = node[`on${event.type}`](event) ?? event.result;
      };
      for (const node of [...path].reverse()) if (!event.stopped) call(node, true);
      for (const node of event.bubbles === false ? [this] : path) if (!event.stopped) call(node, false);
      return !event.defaultPrevented;
    }
  }
  class Node extends Target {
    constructor(document = null) { super(); this.ownerDocument = document; this.parentNode = null; this.childNodes = []; }
    get parentElement() { return this.parentNode instanceof Element ? this.parentNode : null; }
    get children() { return this.childNodes.filter(node => node instanceof Element); }
    get firstChild() { return this.childNodes[0] || null; }
    get isConnected() { let node = this; while (node.parentNode) node = node.parentNode; return node === this.ownerDocument; }
    get textContent() { return this.childNodes.map(node => node.textContent).join(''); }
    set textContent(value) { this.replaceChildren(...(String(value) ? [new Text(this.ownerDocument, String(value))] : [])); }
    Insert(at, nodes) {
      for (const item of nodes) {
        const list = item instanceof Fragment ? [...item.childNodes] : [item instanceof Node ? item : new Text(this.ownerDocument, String(item))];
        for (const node of list) { if (node.contains(this)) throw new Error('親を子の中へは入れられません。'); const before = node.parentNode === this && this.childNodes.indexOf(node) < at; node.remove(); if (before) at--; node.parentNode = this; this.childNodes.splice(at++, 0, node); }
      }
    }
    append(...nodes) { this.Insert(this.childNodes.length, nodes); }
    prepend(...nodes) { this.Insert(0, nodes); }
    before(...nodes) { this.parentNode?.Insert(this.parentNode.childNodes.indexOf(this), nodes); }
    after(...nodes) { this.parentNode?.Insert(this.parentNode.childNodes.indexOf(this) + 1, nodes); }
    replaceChildren(...nodes) { for (const node of this.childNodes) node.parentNode = null; this.childNodes = []; this.append(...nodes); }
    remove() { if (!this.parentNode) return; this.parentNode.childNodes.splice(this.parentNode.childNodes.indexOf(this), 1); this.parentNode = null; }
    contains(node) { for (let up = node; up; up = up.parentNode) if (up === this) return true; return false; }
    *Descendants() { for (const node of this.childNodes) if (node instanceof Element) { yield node; yield* node.Descendants(); } }
    querySelectorAll(selector) { const test = Selector(selector), found = []; for (const node of this.Descendants()) if (test(node)) found.push(node); return found; }
    querySelector(selector) { const test = Selector(selector); for (const node of this.Descendants()) if (test(node)) return node; return null; }
  }
  class Text extends Node { constructor(document, text) { super(document); this.data = text; } get textContent() { return this.data; } set textContent(value) { this.data = String(value); } }
  class Fragment extends Node {}
  class Element extends Node {
    constructor(document, tag) {
      super(document); this.tagName = tag.toLowerCase(); this.attributes = new Map(); this.dataset = {}; this.classes = new Set(); this.scrollTop = 0; this.clientHeight = 300; this.checked = false;
      this.style = { setProperty(name, value) { this[name] = value; } };
      this.classList = { add: (...names) => names.forEach(name => this.classes.add(name)), remove: (...names) => names.forEach(name => this.classes.delete(name)), contains: name => this.classes.has(name), toggle: (name, force) => { const on = force ?? !this.classes.has(name); if (on) this.classes.add(name); else this.classes.delete(name); return on; } };
    }
    [Symbol.for('nodejs.util.inspect.custom')]() { return `<${this.tagName} class="${this.className}">`; } // 試験が失敗したときに、木の全体を表示しない
    get className() { return [...this.classes].join(' '); } set className(value) { this.classes = new Set(String(value).split(/\s+/).filter(Boolean)); }
    setAttribute(name, value) {
      if (name === 'class') { this.className = value; return; } if (name.startsWith('data-')) { this.dataset[Camel(name.slice(5))] = String(value); return; }
      if (name === 'checked') this.checked = true; if (name === 'id') { if (!byId.has(String(value))) byId.set(String(value), new Set()); byId.get(String(value)).add(this); }
      this.attributes.set(name, String(value));
    }
    getAttribute(name) { return name === 'class' ? this.className : name.startsWith('data-') ? this.dataset[Camel(name.slice(5))] ?? null : this.attributes.get(name) ?? null; }
    hasAttribute(name) { return this.getAttribute(name) !== null; }
    removeAttribute(name) { if (name.startsWith('data-')) delete this.dataset[Camel(name.slice(5))]; else this.attributes.delete(name); }
    get tabIndex() { return Number(this.getAttribute('tabindex') ?? -1); } set tabIndex(value) { this.setAttribute('tabindex', value); }
    get value() { return this.current ?? this.getAttribute('value') ?? ''; } set value(value) { this.current = String(value); }
    get previousElementSibling() { const list = this.parentNode?.children || []; return list[list.indexOf(this) - 1] || null; }
    get nextElementSibling() { const list = this.parentNode?.children || []; return list[list.indexOf(this) + 1] || null; }
    matches(selector) { return Selector(selector)(this); }
    closest(selector) { const test = Selector(selector); for (let node = this; node; node = node.parentElement) if (test(node)) return node; return null; }
    get innerHTML() { return ''; } set innerHTML(text) { this.replaceChildren(); Parse(this, String(text)); }
    focus() { if (!this.disabled && this.isConnected) { this.ownerDocument.activeElement = this; this.before_ = this.value; } }
    // 入力欄を離れたときに、値が変わっていれば change を起こす。
    blur() { if (this.ownerDocument.activeElement !== this) return; this.ownerDocument.activeElement = this.ownerDocument.body; if (this.tagName === 'input' && this.value !== this.before_) this.dispatchEvent(new Event('change', { bubbles: true })); this.dispatchEvent(new Event('blur', { bubbles: false })); }
    // label の中を押すと、ブラウザーと同じく、中の最初の部品（ボタンも含む）が動く。
    click() {
      const label = this.closest('label'), target = label && !this.closest('button,input,select,textarea,a') && label.querySelector('button,input,select,textarea'); if (target) return target.click();
      if (this.disabled) return undefined; if (this.tagName === 'input' && this.type === 'checkbox') this.checked = !this.checked; const event = new Event('click', { bubbles: true }); this.dispatchEvent(event); if (this.tagName === 'input' && this.type === 'checkbox') this.dispatchEvent(new Event('change', { bubbles: true })); return event.result;
    }
    showModal() { if (this.open) throw new Error('すでに開いています。'); this.open = true; }
    close() { if (!this.open) return; this.open = false; this.dispatchEvent(new Event('close', { bubbles: false })); }
    reportValidity() { return true; }
    scrollIntoView() {}
    scrollTo({ top }) { this.scrollTop = top; layout.scrolled?.(this, top); }
    get offsetHeight() { return layout.height?.(this) ?? 0; }
    getBoundingClientRect() { return layout.rect?.(this) ?? { top: 0, y: 0, left: 0, x: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
  }
  for (const name of ['id', 'title', 'type', 'src', 'alt', 'href', 'placeholder', 'role', 'min', 'max', 'step']) Object.defineProperty(Element.prototype, name, { configurable: true, get() { return this.getAttribute(name) ?? (name === 'type' && this.tagName === 'input' ? 'text' : ''); }, set(value) { this.setAttribute(name, value); } });
  for (const name of ['hidden', 'disabled', 'open', 'inert', 'draggable', 'required']) Object.defineProperty(Element.prototype, name, { configurable: true, get() { return this.attributes.has(name) && this.attributes.get(name) !== 'false'; }, set(value) { if (value) this.attributes.set(name, 'true'); else this.attributes.delete(name); } });
  class OptionElement extends Element { get value() { return this.current ?? this.getAttribute('value') ?? this.textContent; } set value(value) { this.current = String(value); } }
  class SelectElement extends Element {
    get options() { return this.querySelectorAll('option'); }
    get selectedOptions() { const list = this.options, chosen = list.find(option => option === this.chosen); return chosen ? [chosen] : this.chosen === null || !list.length ? [] : [list[0]]; }
    get value() { return this.selectedOptions[0]?.value ?? ''; } set value(value) { this.chosen = this.options.find(option => option.value === String(value)) || null; }
  }
  const Make = tag => new (tag === 'select' ? SelectElement : tag === 'option' ? OptionElement : Element)(document, tag);
  function Parse(root, text) {
    let at = root;
    for (const m of text.matchAll(/<!--[\s\S]*?-->|<![^>]*>|<\/([a-zA-Z][\w-]*)\s*>|<([a-zA-Z][\w-]*)((?:\s+[^\s=>/]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?)*)\s*(\/?)>|([^<]+|<)/g)) {
      const [, close, open, attributes, self, content] = m;
      if (content !== undefined) { if (content.trim() || at !== root) at.append(new Text(document, Decode(content))); continue; }
      if (close) { for (let up = at; up && up !== root.parentNode; up = up.parentNode) if (up.tagName === close.toLowerCase()) { at = up === root ? root : up.parentNode; break; } continue; }
      if (!open) continue;
      const node = Make(open.toLowerCase()); for (const a of attributes.matchAll(/([^\s=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s]+)))?/g)) node.setAttribute(a[1], Decode(a[2] ?? a[3] ?? a[4] ?? ''));
      at.append(node); if (!self && !VOID.has(node.tagName)) at = node;
    }
  }
  class Document extends Node {
    get body() { return this.querySelector('body'); }
    createElement(tag) { return Make(tag.toLowerCase()); }
    createDocumentFragment() { return new Fragment(this); }
    getElementById(id) { for (const node of byId.get(id) || []) if (node.id === id && node.isConnected) return node; return null; }
  }
  const document = new Document(); document.ownerDocument = document; Parse(document, html); document.activeElement = document.body;
  function Option(text, value) { const option = Make('option'); option.textContent = text; option.value = value; return option; }
  return { document, globals: { document, Node, Event, Option, HTMLSelectElement: SelectElement, MutationObserver: class { observe() {} disconnect() {} }, CSS: { escape: value => String(value) } } };
}
module.exports = { CreateDom };
