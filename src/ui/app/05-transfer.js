'use strict';
// 画面（app.js）を、読み込み順に分けたもの：プレイリストURL・取り込み・書き出し。全体は、classic script として順に読み込む（index.html）。
function PlaylistURL(prefill = {}) {
  let browser, destinations;
  OpenModal('再生リストURLから追加', `
    <label class="field">URL<textarea id="playlist-source-url" maxlength="8192" placeholder="【動画名】 https://www.bilibili.com/video/BV…/" required></textarea></label>
    <div class="playlist-url-actions"><button id="playlist-fetch" type="button" class="button secondary">リストを取得</button><button id="playlist-fetch-cancel" type="button" class="button secondary" disabled>取得を中断</button></div>
    <select id="playlist-sources" aria-label="追加元の再生リスト" class="hidden"></select>
    <div id="playlist-navigation" class="playlist-navigation hidden"><button id="playlist-parent" type="button" class="button secondary">← 前の一覧へ戻る</button><span id="playlist-path"></span></div>
    <p id="playlist-message" class="status-detail" role="status" aria-live="polite"></p>
    <div id="playlist-selection-tools" class="selection-tools hidden"><button id="playlist-select-all" type="button" class="button secondary">すべて選択</button><button id="playlist-select-none" type="button" class="button secondary">選択を解除</button><span id="playlist-selected-count"></span></div>
    <input id="playlist-video-filter" class="set-input full hidden" type="search" placeholder="曲名で検索" aria-label="一覧の動画を検索"><div id="playlist-videos" class="favorite-list"></div>`, async () => {
    if (!browser.ready || !browser.selected.size) throw new Error('取得が完了してから、追加する動画にチェックしてください。');
    return AddSelected({ type: 'add-videos', videos: [...browser.selected].map(([url, title]) => ({ url, title, duration: browser.metadata?.get(url)?.duration })) }, destinations());
  }, '選択した動画を追加');
  destinations = AddDestinations({ initialIds: prefill.destinationIds || null });
  const epoch = modalEpoch;
  const visibleVideos = () => (browser.current?.videos || []).filter(v => tree.Matches(`${browser.Title(v)} ${v.title} ${v.videoId}`, $('playlist-video-filter').value));
  const updateSelection = () => {
    const videos = visibleVideos();
    $('playlist-selected-count').textContent = `${browser.selected.size}本を選択中`;
    $('modal-submit').disabled = !browser.ready || !browser.selected.size;
  };
  const render = () => {
    if (epoch !== modalEpoch || !$('modal').open) { browser.Close(); return; }
    const list = browser.current, videos = visibleVideos(), fragment = document.createDocumentFragment();
    for (const [index, video] of videos.entries()) {
      const row = Element('div', 'playlist-video-row'), label = Element('label', 'favorite-row'), checkbox = document.createElement('input');
      checkbox.type = 'checkbox'; checkbox.checked = browser.selected.has(video.url); checkbox.disabled = browser.busy;
      checkbox.onchange = () => { checkbox.checked ? browser.selected.set(video.url, browser.Title(video)) : browser.selected.delete(video.url); updateSelection(); };
      const info = Element('span', '', `${index + 1}. ${video.title || video.videoId}`);
      info.append(Element('small', '', [video.part > 1 ? `パート${video.part}` : '', video.artist].filter(Boolean).join('　')));
      label.append(checkbox, info);
      const details = Element('div', 'playlist-video-info'), field = Element('label', 'video-title-field', '追加する名前'), name = Element('input');
      name.type = 'text'; name.maxLength = 180; name.value = browser.titles.get(video.url) ?? video.title ?? ''; name.disabled = browser.busy;
      name.setAttribute('aria-label', `${video.title || video.videoId}の追加する名前`); name.oninput = () => browser.Rename(video, name.value); field.append(name); details.append(label, field); row.append(details);
      if (list.source.kind !== 'parts') {
        const open = Button('パートを開く →', 'button secondary playlist-child', () => browser.Enter(video), `${video.title || video.videoId}の全パートを開く`);
        open.disabled = browser.busy; row.append(open);
      }
      fragment.append(row);
    }
    $('playlist-videos').replaceChildren(fragment);
    const sourceSelect = $('playlist-sources'), rootSource = browser.parents[0]?.source || list?.source;
    sourceSelect.replaceChildren();
    for (const [index, source] of browser.sources.entries()) { const option = Element('option', '', source.title); option.value = index; sourceSelect.append(option); }
    sourceSelect.value = Math.max(0, browser.sources.indexOf(rootSource)); sourceSelect.disabled = browser.busy;
    sourceSelect.classList.toggle('hidden', browser.sources.length < 2);
    $('playlist-navigation').classList.toggle('hidden', !list); $('playlist-video-filter').classList.toggle('hidden', !list);
    $('playlist-parent').disabled = !browser.parents.length;
    $('playlist-path').textContent = [...browser.parents, ...(list ? [list] : [])].map(p => p.source.title).join(' › ');
    $('playlist-message').textContent = browser.message || '';
    $('playlist-fetch-cancel').disabled = !browser.busy;
    $('playlist-selection-tools').classList.toggle('hidden', !videos.length);
    $('playlist-select-all').disabled = browser.busy; $('playlist-select-none').disabled = browser.busy;
    updateSelection();
  };
  browser = new window.FavecusPlaylistReader.PlaylistBrowser(api, render);
  $('playlist-fetch').onclick = () => browser.Search($('playlist-source-url').value);
  $('playlist-sources').onchange = () => browser.Select(Number($('playlist-sources').value));
  $('playlist-parent').onclick = () => browser.Back();
  $('playlist-fetch-cancel').onclick = () => browser.Cancel();
  $('playlist-video-filter').oninput = render;
  $('playlist-select-all').onclick = () => { for (const video of visibleVideos()) browser.selected.set(video.url, browser.Title(video)); render(); };
  $('playlist-select-none').onclick = () => { browser.selected.clear(); render(); };
  cancelModal = async () => browser.Close();
  render();
  if (prefill.url) { $('playlist-source-url').value = prefill.url; void browser.Search(prefill.url); }
}
function Transfer() {
  const status = Element('p', 'set-note'); status.id = 'share-status'; status.setAttribute('role', 'status'); let busy = false;
  const buttons = [], button = (label, className, run) => { const node = Button(label, `button ${className}`, () => perform(run)); buttons.push(node); return node; };
  const output = mode => async () => {
    status.textContent = '書き出しています…';
    const result = await api.exportLibrary({ mode }); if (!valid()) return;
    if (!result) { status.textContent = ''; return; }
    status.textContent = mode === 'information' ? `書き出しました。${result.omitted ? `PCのファイル${result.omitted}件は、曲の情報だけが入っています。` : ''}` : `動画・音声${result.downloaded || 0}件と一緒に書き出しました。${result.missing ? `見つからないファイルが${result.missing}件ありました。` : ''}`;
  };
  SettingsPage('書き出しと取り込み', LanGroup(),
    SettingsGroup('書き出す（すべてのプレイリスト）', SettingsRow('プレイリストだけ', 'リスト名、階層、並び順、曲名、動画のURLを書き出します。ほかのPCやスマートフォンへ移すときに使います。', button('書き出す', 'secondary', output('information'))),
      SettingsRow('動画と音声も一緒に', '保存済みの動画・音声・サムネイルと、PCから追加したファイルもZIPに入れます。', button('書き出す', 'secondary', output('media')))),
    SettingsGroup('取り込む', SettingsRow('書き出したファイル（JSON・ZIP）', '', button('ファイルを選ぶ', 'secondary', async () => {
      const result = await api.importLibrary(); if (!result) return; if (!valid()) { await api.cancelImport(result.id); return; } ImportSelection(result);
    }))), status);
  const epoch = modalEpoch, valid = () => epoch === modalEpoch && $('modal').open;
  const perform = task => Run(async () => {
    if (busy) return; busy = true; for (const node of buttons) node.disabled = true;
    try { await task(); } catch (error) { if (valid()) status.textContent = `完了できませんでした。${error.message}`; throw error; } finally { busy = false; for (const node of buttons) node.disabled = false; }
  });
}
// ---- iPhoneへ送る（同じWi-Fi）。状態はmainからの 'lan' イベントで更新する。
const LanLabel = status => status.error || (status.sending ? `送っています（${status.sent + 1}件目）` : status.running ? (status.sent ? `${status.sent}件送りました` : '接続を待っています') : 'オフ');
// QRコードは、画面の配色に関係なく白地に黒で、まわりに4マスの余白を付けて描く（読み取りに必要）。
function LanImage(code) {
  const size = code.length + 8, path = code.flatMap((row, y) => row.map((dark, x) => dark ? `M${x + 4} ${y + 4}h1v1h-1z` : '')).join('');
  return `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${size} ${size}" shape-rendering="crispEdges"><path fill="#fff" d="M0 0h${size}v${size}H0z"/><path d="${path}"/></svg>`)}`;
}
function PaintLan(status) {
  if (!$('lan-state') || !$('modal').open) return;
  $('lan-on').checked = status.enabled; $('lan-on').disabled = !status.available;
  $('lan-state').textContent = status.available ? LanLabel(status) : 'この環境では接続の情報を安全に保存できないため、使えません。'; $('lan-state').classList.toggle('warn', !status.available || !!status.error);
  $('lan-pair').classList.toggle('hidden', !status.code); if (status.code) $('lan-code').src = LanImage(status.code);
}
function LanGroup() {
  const value = Element('span', 'set-value'); value.id = 'lan-state'; value.setAttribute('role', 'status');
  const toggle = Switch('iPhoneから受け取れるようにする', false, async on => { const status = await api.lan(on ? 'enable' : 'disable'); if (on && $('lan-pair')) $('lan-pair').open = true; PaintLan(status); },
    '同じWi-FiのiPhoneへ、iPhoneにない動画と音声だけを送ります。曲やリストは変わりません。オンの間は、このアプリを開いているときだけ接続を待ちます。初めてオンにするとWindowsが通信の許可を求めることがあるので、「許可」を選んでください。');
  toggle.querySelector('input').id = 'lan-on';
  const pair = Element('details', 'set-details hidden'), summary = Element('summary', 'set-row'), code = Element('img', 'lan-code'); pair.id = 'lan-pair'; code.id = 'lan-code'; code.alt = 'iPhoneをつなぐQRコード';
  const renew = RowButton('QRコードを作り直す', () => Confirm(renew, 'つないだことのあるiPhoneは、新しいQRコードを読み取るまで受け取れなくなります。', '作り直す', () => Run(async () => { PaintLan(await api.lan('renew')); Toast('QRコードを作り直しました。'); })), 'danger'), line = Element('div', 'set-row end');
  summary.append(Element('span', 'set-label', 'iPhoneをつなぐ'), Icon('down')); line.append(renew);
  pair.append(summary, code, Element('p', 'set-note', 'iPhoneのカメラで読み取り、FavecusPlayerを開きます。読み取るのは最初の1回だけです。\nこのQRコードがあれば曲のファイルを受け取れるため、ほかの人に見せないでください。'), line);
  Run(async () => { const status = await api.lan('status'); if ($('lan-state') === value) PaintLan(status); });
  return SettingsGroup('iPhoneへ送る（同じWi-Fi）', toggle, SettingsRow('状態', '', value), pair);
}
function ImportSelection(plan) {
  const incoming = { ...plan, playlists: plan.playlists.map(p => ({ ...p, entries: [] })) }, selected = new Set(), expanded = new Set();
  // 同じ内容のリストがもうあるものは、「すべて」には含めない（1つずつ選べば、別のリストとして増やせる）
  const fresh = plan.playlists.filter(p => !p.identical).map(p => p.id);
  let picker, destination, importing = false;
  const commit = async (ids, fillOnly = false) => {
    if (importing) return false;
    if (!ids.length && !fillOnly) throw new Error('取り込むリストにチェックしてください。');
    const epoch = modalEpoch, prevCancel = cancelModal;
    cancelModal = null;
    importing = true; $('archive-import-all').disabled = true;
    try {
      const result = await api.commitImport(plan.id, ids, fillOnly ? { fillOnly: true } : { parentId: destination.get() });
      const sameModal = epoch === modalEpoch && $('modal').open;
      state = result.state;
      if (sameModal && result.imported) { allListsView = false; tree.ExpandTo(state, state.activePlaylistId, expandedLists); }
      Render();
      const media = (result.downloaded || 0) + (result.filled || 0);
      Toast(`${result.imported ? `リストを${result.imported}個取り込みました。` : ''}${media ? `動画・音声${media}件${result.imported ? 'も' : 'を'}取り込みました。` : result.imported ? '' : '新しく取り込むものはありませんでした。'}${result.missing ? `見つからないファイルが${result.missing}件ありました。` : ''}${result.unreadable ? `ファイル${result.unreadable}件は、壊れていて読み取れませんでした。` : ''}${result.omitted ? `PCのファイル${result.omitted}件は、曲の情報だけ取り込みました。` : ''}`);
      if (!sameModal) return false;
    } catch (error) {
      if (epoch === modalEpoch && $('modal').open) cancelModal = prevCancel;
      throw error;
    } finally { importing = false; if ($('archive-import-all')) $('archive-import-all').disabled = false; }
  };
  OpenModal('プレイリストを取り込む', '<p id="archive-content-summary" class="form-note"></p><div><p class="settings-group-title">取り込み先</p><div id="archive-parent"></div></div><div><p id="archive-lists-label" class="settings-group-title">取り込むリスト</p><input id="archive-search" class="set-input full" type="search" placeholder="リスト名で検索" aria-label="取り込むリストを検索"></div><div class="settings-actions"><button id="archive-select-all" type="button" class="button secondary">すべて選択</button><button id="archive-select-none" type="button" class="button secondary">選択を解除</button><button id="archive-import-all" type="button" class="button secondary">すべて取り込む</button></div><div id="archive-fill" hidden><p class="form-note"></p><button type="button" class="button secondary">動画・音声だけを取り込む</button></div><p id="archive-selection-summary" class="form-note" role="status"></p><div id="archive-lists" class="archive-lists"></div>', () => commit(picker.get()), '選択したリストを取り込む');
  $('archive-content-summary').textContent = plan.mode === 'information' ? '曲の情報だけのファイルです。動画・音声は入っていません。' : plan.mode === 'media' ? '動画・音声も一緒に取り込みます。' : '';
  $('archive-lists-label').append(TipButton('リストを選ぶと、中のリストも一緒に選ばれます。中のリストだけを選ぶと、上のリストは名前だけ取り込みます。同じ名前のリストがあるときは、別の名前で追加します。「もうあります」は、同じ内容のリストがあるものです。選ぶと、別のリストとして増えます。'));
  if (plan.fillable) {
    const fill = $('archive-fill'); fill.hidden = false;
    fill.querySelector('p').textContent = `このPCにある曲で、まだない動画・音声${plan.fillable}件も一緒に取り込みます。`;
    fill.querySelector('button').onclick = () => PerformModal(() => commit([], true), true);
  }
  cancelModal = () => api.cancelImport(plan.id);
  destination = window.FavecusParentPicker($('archive-parent'), state, { selected: null, label: 'リスト名で検索', ...PickerThumbOptions($('archive-parent')) });
  const summary = () => {
    const value = tree.Selection(incoming, [...selected], plan.playlists.filter(p => p.identical).map(p => p.id));
    $('archive-selection-summary').textContent = `${value.playlists.length - value.ancestorIds.length}個を選択中${value.ancestorIds.length ? `（ほかに${value.ancestorIds.length}個は、名前だけ取り込みます）` : ''}`;
  };
  const render = () => {
    $('archive-lists').replaceChildren();
    picker = window.FavecusTreeView($('archive-lists'), incoming, { selected, expanded, checkboxes: true, selectChildren: true, query: $('archive-search').value,
      count: p => `${p.count}曲${p.downloaded ? `（保存済み${p.downloaded}件）` : ''}${p.identical ? '　もうあります' : p.sameName ? '　同じ名前あり' : ''}`, onChange: summary }); summary();
  };
  $('archive-search').oninput = render;
  $('archive-select-all').onclick = () => { for (const id of fresh) selected.add(id); render(); };
  $('archive-select-none').onclick = () => { selected.clear(); render(); };
  $('archive-import-all').onclick = () => PerformModal(() => {
    if (!fresh.length && !plan.fillable) throw new Error('同じ内容のリストがもうあります。新しく取り込むものはありません。');
    return commit(fresh, !fresh.length);
  }, true);
  render();
}
