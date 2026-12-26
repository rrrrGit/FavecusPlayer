'use strict';
// 画面（app.js）を、読み込み順に分けたもの：曲・リストの追加、既存の曲、リストの操作メニュー。全体は、classic script として順に読み込む（index.html）。
const RECENT_DESTINATIONS_KEY = 'favecus-recent-destinations';
let recentDestinations = (() => {
  try {
    const raw = typeof localStorage !== 'undefined' ? localStorage.getItem(RECENT_DESTINATIONS_KEY) : null;
    const parsed = raw ? JSON.parse(raw) : [];
    return Array.isArray(parsed) ? parsed.filter(id => typeof id === 'string').slice(0, 5) : [];
  } catch { return []; }
})();
function RecordRecentDestinations(ids) {
  if (!Array.isArray(ids) || !ids.length) return;
  const next = [...ids.filter(id => typeof id === 'string'), ...recentDestinations];
  recentDestinations = [...new Set(next)].slice(0, 5);
  try { if (typeof localStorage !== 'undefined') localStorage.setItem(RECENT_DESTINATIONS_KEY, JSON.stringify(recentDestinations)); } catch { /* 永続化不可環境ではメモリ保持のみ */ }
}
function AddDestinations({ exclude = [], initialIds = null } = {}) {
  const excluded = () => typeof exclude === 'function' ? exclude() : exclude;
  const activeId = List().id, selected = new Set(initialIds || (excluded().includes(activeId) ? [] : [activeId])), box = Element('fieldset', 'add-destinations');
  box.append(Element('legend', '', '追加先'));
  const recentBox = Element('div', 'recent-destinations hidden'), choices = Element('div', 'destination-choices'), expanded = new Set(), revealed = new Set(); let picker;
  const recentThumbs = PickerThumbOptions(recentBox), choiceThumbs = PickerThumbOptions(choices);
  for (const id of selected) tree.ExpandTo(state, id, expanded);
  const search = Element('input', 'destination-search'), check = Element('details', 'set-details destination-check'), trackSearch = Element('input', 'destination-track-search'), results = Element('div', 'destination-results');
  search.type = trackSearch.type = 'search'; search.placeholder = 'リスト名で検索'; trackSearch.placeholder = '曲名で検索';
  search.setAttribute('aria-label', '追加先のプレイリストを検索'); trackSearch.setAttribute('aria-label', '追加先に入っている曲を検索');
  check.append(Element('summary', '', '追加先に入っている曲を調べる'), trackSearch, results);
  const inspect = () => {
    results.replaceChildren(); const query = trackSearch.value.trim(); if (!query) return;
    const ids = [...selected].filter(id => !excluded().includes(id)), matches = tree.RawWalk(state, ids).flatMap(p => p.entries.filter(e => tree.Matches(`${EntryTitle(e)} ${e.url || ''}`, query)).map(e => ({ p, e })));
    if (!matches.length) results.append(Element('p', 'set-note', ids.length ? '見つかりませんでした。' : '追加先を選んでください。'));
    for (const { p, e } of matches.slice(0, 100)) { const row = Element('p', 'destination-result'); row.append(Element('strong', '', EntryTitle(e)), Element('small', '', tree.Path(state, p.id).map(p => p.name).join(' › '))); results.append(row); }
  };
  const renderRecent = () => {
    recentThumbs.onBeforeRender(); recentBox.replaceChildren();
    const byId = new Map(state.playlists.map(p => [p.id, p])), items = recentDestinations.filter(id => byId.has(id) && !excluded().includes(id));
    recentBox.classList.toggle('hidden', !items.length); if (!items.length) return;
    recentBox.append(Element('span', 'recent-dest-label', '最近使った追加先')); const list = Element('div', 'recent-dest-list');
    for (const id of items) {
      const p = byId.get(id), isOn = selected.has(id);
      const chip = Button('', 'recent-dest-chip' + (isOn ? ' selected' : ''), () => { picker?.get(); if (selected.has(id)) selected.delete(id); else { selected.add(id); tree.ExpandTo(state, id, expanded); } render(); }, `${p.name}を${isOn ? '解除' : '選択'}`);
      chip.dataset.playlistId = id; chip.setAttribute('aria-pressed', String(isOn));
      const thumb = Element('img', 'picker-thumb'); thumb.src = 'music.png'; thumb.alt = ''; thumb.draggable = false; recentThumbs.decorateThumb(thumb, id);
      chip.append(thumb, Element('span', 'recent-dest-name', p.name)); list.append(chip);
    }
    recentBox.append(list);
  };
  const render = () => {
    for (const id of excluded()) if (!revealed.has(id)) { tree.ExpandTo(state, id, expanded); revealed.add(id); }
    choices.replaceChildren();
    picker = window.FavecusTreeView(choices, state, { checkboxes: true, expanded, selected, query: search.value, disabled: id => excluded().includes(id), ...choiceThumbs, onChange: () => { renderRecent(); inspect(); } });
    renderRecent(); inspect();
  };
  search.oninput = () => { picker?.get(); render(); }; trackSearch.oninput = inspect;
  const create = Button('＋ プレイリストを作成', 'button secondary destination-create', () => NewList(null, create, id => { picker.get(); selected.add(id); tree.ExpandTo(state, id, expanded); render(); }, { choose: true }));
  box.append(recentBox, search, choices, create, check); $('modal-body').append(box); render();
  const get = () => { const ids = picker.get().filter(id => !excluded().includes(id)); if (!ids.length) throw new Error('追加先を選んでください。'); return ids; };
  get.refresh = () => { picker.get(); for (const id of excluded()) selected.delete(id); render(); };
  return get;
}
async function ReviewAddition(plan, epoch, onComplete) {
  if (!plan) return false;
  if (epoch !== modalEpoch) { await api.cancelAdd(plan.id); return false; }
  let reviewEpoch = epoch;
  const finish = async allowedIds => {
    const prevCancel = cancelModal; cancelModal = null;
    try {
      const result = await api.commitAdd(plan.id, allowedIds);
      if (reviewEpoch === modalEpoch) {
        state = result.state; Render(); if (plan.destinationIds) RecordRecentDestinations(plan.destinationIds); onComplete?.(result);
        Toast(`${result.added}曲を追加しました。${result.skipped ? `重複した${result.skipped}曲は追加していません。` : ''}${(plan.warnings || []).join(' ')}`);
      }
      return result;
    } catch (error) { if (reviewEpoch === modalEpoch && $('modal').open) cancelModal = prevCancel; throw error; }
  };
  if (!plan.conflicts?.length) { cancelModal = () => api.cancelAdd(plan.id); return await finish([]); }
  OpenModal('重複している曲', `<p class="form-note" id="duplicate-summary"></p>
    <div class="selection-tools"><button id="duplicate-all" type="button" class="button secondary">すべて選ぶ</button><button id="duplicate-none" type="button" class="button secondary">選択を外す</button><span id="duplicate-count" role="status"></span></div>
    <div id="duplicate-list" class="duplicate-list"></div>`, () => finish([...$('duplicate-list').querySelectorAll('input:checked')].map(input => input.value)), '追加');
  reviewEpoch = modalEpoch; cancelModal = () => api.cancelAdd(plan.id); $('modal-cancel').textContent = '追加をやめる';
  $('duplicate-summary').textContent = `重複していても追加する曲を選んでください。${plan.normalCount ? `重複していない${plan.normalCount}曲は、そのまま追加します。` : ''}${(plan.warnings || []).join(' ')}`;
  const updateCount = () => { $('duplicate-count').textContent = `${$('duplicate-list').querySelectorAll('input:checked').length}曲を選択`; $('modal-submit').disabled = !plan.normalCount && !$('duplicate-list').querySelector('input:checked'); };
  for (const candidate of plan.conflicts) {
    const row = Element('div', 'duplicate-row'), label = Element('label', 'check-row'), input = Element('input'); input.type = 'checkbox'; input.value = candidate.id; input.checked = false; input.onchange = updateCount;
    label.append(input, Element('strong', '', candidate.title)); row.append(label, Element('small', '', `${candidate.playlistName}に登録済み：${[...new Set(candidate.matches.map(match => match.title))].join('、')}`)); SetTitle(row, candidate.url || ''); $('duplicate-list').append(row);
  }
  for (const [id, checked] of [['duplicate-all', true], ['duplicate-none', false]]) $(id).onclick = () => { for (const input of $('duplicate-list').querySelectorAll('input')) input.checked = checked; updateCount(); };
  updateCount(); return false;
}
async function AddSelected(action, destinationIds, onComplete) {
  const epoch = modalEpoch;
  const plan = await api.prepareAdd({ ...action, destinationIds });
  return ReviewAddition(plan ? { ...plan, destinationIds } : plan, epoch, onComplete);
}
function AddURL(prefill = {}) {
  let destinations, resolved = null, readInput = '', request = 0, timer = 0;
  const defaultNote = '動画と再生リストのURLを使えます。動画は1行に1つ、100件まで入力できます。';
  OpenModal('URLから追加', `<label class="field">bilibiliのURL<textarea id="url-input" maxlength="8192" placeholder="https://www.bilibili.com/video/BV…" required></textarea></label>
    <p id="url-analysis" class="set-note" role="status">${defaultNote}</p>
    <label id="url-single" class="field hidden">曲名<input id="url-title" maxlength="180"></label>
    <div id="url-related" class="settings-actions hidden"></div>`, async () => {
    if (!resolved || readInput !== $('url-input').value.trim()) { await analyze(); return false; }
    if (resolved.kind === 'videos') return AddSelected({ type: 'add-videos', videos: resolved.videos }, destinations());
    if (resolved.kind !== 'video') throw new Error('再生リストを開いて、曲を選んでください。');
    return AddSelected({ type: 'add-videos', videos: [{ ...resolved.video, title: $('url-title').value }] }, destinations());
  }, '追加');
  destinations = AddDestinations(); const epoch = modalEpoch, say = (text, warn = false) => { $('url-analysis').textContent = text; $('url-analysis').classList.toggle('warn', warn); $('url-analysis').classList.toggle('hidden', !text); };
  const chosen = () => { try { return destinations(); } catch { return []; } };
  $('url-input').value = prefill.url || ''; $('url-title').value = prefill.title || ''; $('modal-submit').disabled = true;
  const analyze = async () => {
    const value = $('url-input').value.trim(), token = ++request; if (!value) return; $('modal-submit').disabled = true; $('url-related').classList.add('hidden'); say('確認しています…');
    try {
      const result = await api.resolveURL(value);
      if (epoch !== modalEpoch || token !== request || value !== $('url-input').value.trim()) return;
      resolved = result; readInput = value;
      if (result.kind === 'playlist') { PlaylistURL({ url: value, sources: result.sources, destinationIds: chosen() }); return; }
      $('modal-submit').disabled = false;
      if (result.kind === 'videos') { $('url-single').classList.add('hidden'); $('url-related').classList.add('hidden'); say(`${result.videos.length}曲を追加できます。`); return; }
      say(''); $('url-single').classList.remove('hidden'); if (!$('url-title').value) $('url-title').value = result.video.title || '';
      $('url-related').replaceChildren(); $('url-related').classList.toggle('hidden', !result.sources.length);
      if (result.sources.length) $('url-related').append(Button('この動画の全パートと再生リストから選ぶ', 'button secondary', () => PlaylistURL({ url: value, sources: result.sources, destinationIds: chosen() })));
    } catch (error) {
      if (epoch !== modalEpoch || token !== request) return;
      resolved = null; say(error.message, true);
      $('url-related').replaceChildren(Button('もう一度確認', 'button secondary', analyze)); $('url-related').classList.remove('hidden');
    }
  };
  // 入力が止まったら、自動で確認する（「読み込み」を押す手間をなくす）。
  $('url-input').oninput = () => {
    request++; resolved = null; $('url-title').value = ''; $('modal-submit').disabled = true; $('url-single').classList.add('hidden'); $('url-related').classList.add('hidden'); clearTimeout(timer);
    if (!$('url-input').value.trim()) { say(defaultNote); return; }
    say('');
    timer = setTimeout(() => { if (epoch === modalEpoch) void analyze(); }, 600);
  };
  $('url-input').focus?.(); if (prefill.url) void analyze();
}
function AddLocalFiles() {
  let destinations;
  const add = prepare => async () => { const epoch = modalEpoch, ids = destinations(), plan = await prepare(ids); return ReviewAddition(plan ? { ...plan, destinationIds: ids } : plan, epoch); };
  OpenModal('ファイルを追加', '<p class="set-note">動画と音楽のファイルをアプリの中へコピーします。元のファイルは変わりません。</p>', add(ids => api.prepareFiles(ids)), 'ファイルを選ぶ');
  $('modal-actions').append(Button('フォルダーを選ぶ', 'button secondary', () => PerformModal(add(ids => api.prepareFolder(ids)), true)));
  destinations = AddDestinations();
}
function ExistingTracks() {
  const selected = new Map(); let destinations, sourcePicker;
  OpenModal('既存のリストから曲を追加', `<details id="existing-from" class="set-details"><summary class="set-row"><span class="set-label">追加元</span><span id="existing-name" class="set-value"></span><span class="icon"><svg aria-hidden="true"><use href="icons.svg#down"/></svg></span></summary><div id="existing-source"></div></details>
    <label class="field">曲<input id="existing-filter" type="search" placeholder="曲名で検索"></label>
    <div class="selection-tools"><button id="existing-all" type="button" class="button secondary">すべて選ぶ</button><button id="existing-none" type="button" class="button secondary">選択を外す</button><span id="existing-count" role="status"></span></div>
    <div id="existing-tracks" class="favorite-list"></div>`, () => AddSelected({ type: 'add-existing', entries: [...selected.values()] }, destinations()), '追加');
  const move = Button('移動', 'button secondary', () => PerformModal(async () => {
    const destinationIds = destinations(), entries = [...selected.values()], beforeDestIds = SnapshotPlaylistEntryIds(destinationIds), placements = new Map(entries.map(e => [`${e.playlistId}:${e.entryId}`, EntryPlacement(e.playlistId, e.entryId)]));
    const result = await api.moveTracks({ entries, destinationIds }); RecordRecentDestinations(destinationIds); state = result.state; Render();
    Toast(`${result.moved ?? entries.length}曲を移動しました。`, { undo: BuildMoveUndo(beforeDestIds, (result.mappings || []).map(m => ({ ...m, ...(placements.get(`${m.playlistId}:${m.entryId}`) || {}) }))) });
  }, true)); move.title = '元のリストから外して移します'; $('modal-actions').append(move);
  destinations = AddDestinations({ exclude: () => [...new Set([sourcePicker?.get(), ...[...selected.values()].map(e => e.playlistId)].filter(Boolean))] });
  let visible = [];
  const updateCount = () => { destinations.refresh(); $('existing-count').textContent = `${selected.size}曲を選択`; $('modal-submit').disabled = move.disabled = !selected.size; };
  const render = () => {
    const filter = $('existing-filter').value.trim().toLowerCase(), source = sourcePicker?.get(), seen = new Set(), nodes = []; visible = []; $('existing-name').textContent = state.playlists.find(p => p.id === source)?.name || 'すべてのリスト';
    for (const p of state.playlists) if (!source || source === p.id) for (const entry of p.entries) {
      const key = `${p.id}:${entry.id}`; if (seen.has(key) || !`${EntryTitle(entry)} ${entry.videoId || ''}`.toLowerCase().includes(filter)) continue;
      seen.add(key); const ref = { playlistId: p.id, entryId: entry.id }; visible.push({ key, ref });
      const label = Element('label', 'favorite-row'), input = Element('input'); input.type = 'checkbox'; input.checked = selected.has(key); input.onchange = () => { input.checked ? selected.set(key, ref) : selected.delete(key); updateCount(); };
      const title = Element('span', '', EntryTitle(entry)); if (!source) title.append(Element('small', '', p.name)); label.append(input, title); nodes.push(label);
    }
    if (!visible.length) nodes.push(Element('p', 'set-note', filter ? '見つかりませんでした。' : 'このリストに曲はありません。')); $('existing-tracks').replaceChildren(...nodes); updateCount();
  };
  sourcePicker = window.FavecusParentPicker($('existing-source'), state, { selected: state.playlists.find(p => p.id !== List().id && p.entries.length)?.id || null, rootLabel: 'すべてのリスト', label: 'リスト名で検索', ...PickerThumbOptions($('existing-source')), onChange: () => { $('existing-from').open = false; render(); } });
  $('existing-filter').oninput = render; $('existing-all').onclick = () => { for (const { key, ref } of visible) selected.set(key, ref); render(); }; $('existing-none').onclick = () => { selected.clear(); render(); }; render();
}
// 作成：押したボタンの下で、名前だけを入れる。onCreated があるときは、開いている画面をそのままにして、作ったリストを渡す。
// choose を渡すと、開いているリストの中に作ることも選べる。
function NewList(parentId = null, anchor = $('new-list'), onCreated = null, { choose = false } = {}) {
  const parent = state.playlists.find(p => p.id === parentId), here = List();
  OpenPopup(anchor, 'プレイリストを作成', box => {
    const input = Element('input', 'set-input'), notice = Element('p', 'set-note warn hidden'), create = Button('作成', 'button primary', () => submit());
    input.maxLength = 60; input.placeholder = 'プレイリスト名'; input.setAttribute('aria-label', 'プレイリスト名'); input.setAttribute('autofocus', '');
    const submit = async () => {
      if (create.disabled) return; if (!input.value.trim()) return input.focus(); create.disabled = true; const previous = new Set(state.playlists.map(p => p.id));
      try {
        await Action({ type: 'create', name: input.value, parentId, ...(onCreated ? { select: false } : {}) }); ClosePopup();
        if (onCreated) return onCreated(state.playlists.find(p => !previous.has(p.id))?.id);
        ExpandToOpened(state.activePlaylistId); allListsView = false; Render();
      } catch (error) { notice.textContent = error.message; notice.classList.remove('hidden'); create.disabled = false; }
    };
    input.onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); void submit(); } };
    const row = Element('div', 'popup-form'); row.append(input, create);
    box.append(Element('p', 'popup-title', parent ? `「${parent.name}」の中に作成` : 'プレイリストを作成'), row, notice);
    if (choose) PopupField(box, '作る場所', Chips('作る場所', [['', 'いちばん上'], [here.id, `「${here.name}」の中`]], '', value => { parentId = value || null; }));
  }, { className: 'popup-create' });
}
function ExistingMenu() {
  OpenMenu($('add-existing'), '既存のリストから追加', [['曲を選んで追加', ExistingTracks, { icon: 'list' }], ['リストごと中に入れる', AttachPlaylists, { icon: 'folder' }]]);
}
function AttachPlaylists() {
  const parent = List(), expanded = new Set(); tree.ExpandTo(state, parent.id, expanded); let picker;
  OpenModal(`「${parent.name}」に入れるリスト`, '<div id="attach-lists" class="destination-choices"></div>', async () => { await Action({ type: 'playlist-attach', playlistId: parent.id, ids: picker.get(), removeOriginal: remove.querySelector('input').checked }); }, '入れる');
  const remove = Switch('元の場所から移す', false, () => {}, 'オフのときは、同じリストが両方の場所に出ます。どちらで曲を変えても、もう片方にも反映されます。');
  const card = Element('div', 'set-card'); card.append(remove); $('modal-body').append(card);
  picker = window.FavecusTreeView($('attach-lists'), state, { checkboxes: true, expanded, disabled: id => !tree.CanParent(state, id, parent.id), ...PickerThumbOptions($('attach-lists')) });
}
function MovePlaylist(id) {
  let picker; const list = state.playlists.find(p => p.id === id);
  OpenModal(`「${list.name}」を移動`, '<div id="move-parent"></div>', () => Action({ type: 'playlist-move', playlistId: id, parentId: picker.get() }), '移動');
  picker = window.FavecusParentPicker($('move-parent'), state, { excludeId: id, ...PickerThumbOptions($('move-parent')) });
  const create = Button('＋ 新しいプレイリストの中へ', 'button secondary', () => NewList(null, create, async parentId => { await Action({ type: 'playlist-move', playlistId: id, parentId }); CloseModal(); })); $('modal-body').append(create);
}
const PlaylistRowNode = id => playlistRows.get(id) || document.querySelector(`#playlists [data-playlist-id="${CSS.escape(id)}"]`) || $('list-title');
function DropPlaylist(item, targetId, mode, parentId) {
  if (mode !== 'child') return Run(() => Action({ type: 'playlist-reorder', playlistId: item.id, parentId, targetId, after: mode === 'after' }));
  if (!tree.CanParent(state, item.id, targetId)) { Toast('自分の中にあるリストへは移動できません。'); return; }
  const name = id => state.playlists.find(p => p.id === id)?.name || '';
  OpenMenu(PlaylistRowNode(targetId), 'リストの移動', [[`「${name(item.id)}」を「${name(targetId)}」の中へ移動`, () => Action({ type: 'playlist-move', playlistId: item.id, parentId: targetId }), { icon: 'move' }], ['キャンセル', () => {}, { icon: 'close' }]]);
}
const LIST_SORTS = [['manual', '手動'], ['name', '名前'], ['count-desc', '曲が多い順'], ['count-asc', '曲が少ない順'], ['added', '最近曲を追加した順'], ['created-desc', '作成が新しい順'], ['created-asc', '作成が古い順']];
function SortLists(anchor = $('sort-lists')) {
  const now = state.settings.playlistSort || 'manual';
  OpenMenu(anchor, 'プレイリストの並べ替え', LIST_SORTS.map(([value, label]) => [label, () => Action({ type: 'settings', settings: { playlistSort: value } }), { checked: value === now }]));
}
function PlaylistLockStatus(p, inherited) {
  const value = tree.LockValue(p);
  return value === true ? '中のリストも含めてロック中' : value === 'self' ? 'このリストをロック中' : inherited ? '上のリストでロック中' : 'ロックなし';
}
function PlaylistLockDialog(p, anchor = $('list-lock')) {
  if (!p) return;
  const inherited = tree.InheritedLocks(state).has(p.id), own = tree.LockValue(p) || false;
  const set = value => () => Action({ type: 'playlist-lock', playlistId: p.id, locked: !!value, includeChildren: value === true || (!value && own === true) });
  OpenPopup(anchor, '削除ロック', box => {
    box.append(Element('p', 'popup-title', '間違えて削除しないようにする'));
    PopupItems(box, [['ロックしない', set(false), { checked: !own }], ['このリストだけ', set('self'), { checked: own === 'self' }], ['中のリストも含める', set(true), { checked: own === true }]]);
    if (inherited) box.append(Element('p', 'popup-text', '上のリストのロックでも守られています。'));
  }, { role: 'menu' });
}
// リストの編集：「•••」のすぐ下に開き、変えたものはすぐに保存する。
function ListMenu(id = List().id, anchor = $('list-menu')) {
  let rule, loaded = false, draftName = null;
  const p = () => state.playlists.find(list => list.id === id);
  const saveRule = async next => { await api.autoDownloadsSet(id, next); rule = next; if (popup?.box === menuBox) popup.repaint(); };
  // 応答を待つ間に続けて変えても、先に変えたほうを古い値で上書きしない。
  const sending = {};
  const properties = async change => {
    Object.assign(sending, change); const list = p();
    try { await Action({ type: 'playlist-properties', playlistId: id, name: list.name, includeInAll: list.includeInAll !== false, ...sending }); }
    finally { for (const key of Object.keys(change)) if (sending[key] === change[key]) delete sending[key]; }
  };
  const menuBox = OpenPopup(anchor, 'プレイリストの編集', box => {
    const list = p(); if (!list) return;
    const name = Element('input', 'set-input'); name.maxLength = 60; name.value = draftName ?? sending.name ?? list.name; name.setAttribute('aria-label', 'プレイリスト名');
    name.oninput = () => { draftName = name.value; };
    name.onchange = () => { const trimmed = name.value.trim(); draftName = null; if (trimmed && trimmed !== p().name) return Run(() => properties({ name: name.value })); name.value = p().name; }; name.onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); name.blur(); } };
    box.append(name, Switch('全体再生に含める', list.includeInAll !== false, value => properties({ includeInAll: value }), 'オフにすると、ホームからの再生で、このリストと中のリストの曲を流しません。'));
    if (api.autoDownloadsGet && loaded) {
      const mode = !rule ? 'off' : rule.kind === 'audio' ? 'audio' : String(rule.height || 720), keep = { includeChildren: rule?.includeChildren === true }, still = rule?.kind === 'video' ? rule.audioForStillVideo === true : state.settings.audioForStillVideo !== false;
      const field = PopupField(box, '曲を自動で保存（このPC）', TipButton('まだ保存していない曲と、これから追加する曲を保存します。'), Chips('自動保存', [['off', 'しない'], ['audio', '音声'], ['360', '360p'], ['480', '480p'], ['720', '720p'], ['1080', '1080p']], mode, value => saveRule(value === 'off' ? null : value === 'audio' ? { kind: 'audio', height: 720, ...keep } : { kind: 'video', height: Number(value), ...keep, ...(still ? { audioForStillVideo: true } : {}) })));
      if (rule && list.childIds?.length) field.append(Switch('中のリストの曲も保存する', rule.includeChildren === true, value => saveRule({ ...rule, includeChildren: value })));
      if (rule?.kind === 'video') field.append(Switch('静止画だけの動画は音声で保存する', still, value => { const { audioForStillVideo, ...rest } = rule; return saveRule(value ? { ...rest, audioForStillVideo: true } : rest); }));
    }
    const locked = !!list.locked || tree.InheritedLocks(state).has(id);
    PopupItems(box, [null, ['別の場所へ移動', () => MovePlaylist(id), { icon: 'move' }], ['動画・音声を保存', () => DownloadsDialog(null, id), { icon: 'download' }],
      ...(api.removeSaved && list.entries.some(entry => savedKinds.has(entry.url)) ? [['保存したデータを消す', () => RemoveSavedPopup({ playlistId: id }, anchor), { icon: 'trash' }]] : []), ['削除ロック', () => PlaylistLockDialog(p(), anchor), { icon: 'lock' }], null,
      [locked ? '削除（ロック中）' : 'プレイリストを削除', () => DeletePlaylist(id, anchor), { icon: 'trash', danger: true, disabled: locked || state.playlists.length < 2 }]]);
  }, { className: 'popup-edit' });
  if (menuBox && api.autoDownloadsGet) Run(async () => { rule = (await api.autoDownloadsGet())?.[id] || null; loaded = true; if (popup?.box === menuBox) popup.repaint(); });
}
function DeletePlaylist(id, anchor) {
  const list = state.playlists.find(p => p.id === id); let children = false;
  OpenPopup(anchor, 'プレイリストを削除', box => {
    box.append(Element('p', 'popup-title', `「${list.name}」を削除`), Element('p', 'popup-text', '30日間は、設定の「最近削除」から戻せます。'));
    if (list.childIds?.length) box.append(Switch('中のリストも削除する', false, value => { children = value; }, 'ほかの場所にも入っているリストは残ります。'));
    const actions = Element('div', 'popup-actions'); actions.append(Button('キャンセル', 'button secondary', () => ClosePopup(true)), Button('削除', 'button secondary danger', async () => { ClosePopup(); await Action({ type: 'delete', playlistId: id, includeChildren: children }); })); box.append(actions);
  }, { className: 'popup-confirm' });
}
