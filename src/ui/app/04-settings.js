'use strict';
// 画面（app.js）を、読み込み順に分けたもの：アカウント・設定・同期・各設定の画面。全体は、classic script として順に読み込む（index.html）。
function UpdateAccounts() {
  if ($('browse-bilibili')) { $('browse-bilibili').disabled = !accounts.bilibili?.loggedIn; $('browse-bilibili').title = accounts.bilibili?.loggedIn ? 'アプリ内で動画を検索し、表示中の動画を追加します' : '設定のbilibiliからログインすると使えます'; }
  if ($('bili-account-state')) $('bili-account-state').textContent = accounts.bilibili?.loggedIn ? `ログイン済み: ${accounts.bilibili.name}` : accounts.bilibili?.error || '未ログイン';
}
function SetIcon(button, name) {
  const use = button.querySelector('use');
  const href = `icons.svg#${name}`;
  if (use && use.getAttribute?.('href') !== href) use.setAttribute('href', href);
}
function SyncVolume(volume) {
  if (!state) return;
  state.settings.volume = volume; if (volume > 0) lastVolume = volume;
  const percent = Math.round(volume * 100);
  $('transport-volume').value = percent; $('transport-volume-value').textContent = `${percent}%`;
  SetIcon($('mute'), volume === 0 ? 'muted' : 'volume');
  const label = volume === 0 ? 'ミュートを解除' : 'ミュート'; $('mute').title = label; $('mute').setAttribute('aria-label', label); $('mute').setAttribute('aria-pressed', String(volume === 0));
}
function VolumeInput(element) { const volume = Number(element.value) / 100; SyncVolume(volume); Run(() => api.volume(volume)); }
// ---- 設定の画面：分類と並びはiPhone版と同じ。どの項目も、変えるとすぐに保存する。
function Settings() {
  OpenModal('設定', '<nav id="settings-sections" class="settings-sections" aria-label="設定項目"></nav>', null);
  const s = state.settings;
  const discordMeta = statuses.discord?.code === 'connected' ? '接続済み' : s.discordEnabled ? '接続待ち' : 'オフ';
  const groups = [
    ['アカウントと連携', [
      ['bilibili', 'bilibili', BilibiliSettings, accounts.bilibili?.loggedIn ? accounts.bilibili.name : '未ログイン'],
      ['sync', '同期', SyncSettings, syncStatus ? SyncMeta(syncStatus) : ''],
      ['discord', 'Discord', DiscordSettings, discordMeta]
    ]],
    ['再生と表示', [
      ['playback', '再生', PlaybackSettings, downloadInfo.preferSaved === false ? 'オンラインを優先' : '保存済みを優先'],
      ['downloads', '保存', DownloadSettings, ''],
      ['display', '画面とミニプレイヤー', DisplaySettings, ''],
      ['keys', 'ショートカットキー', KeySettings, '']
    ]],
    ['ライブラリ', [
      ['stats', '再生の記録', StatsSettings, ''],
      ['autolist', '自動リスト', AutoListSettings, ''],
      ['title-words', '曲名から消す語句', TitleWordsSettings, `${(s.titleCleanupWords || []).length}語`],
      ['audit', '重複とリンク切れ', AuditSettings, ''],
      ['transfer', '書き出しと取り込み', Transfer, ''],
      ['trash', '最近削除', TrashSettings, '']
    ]],
    ['アプリ', [
      ['release', '更新', ReleaseSettings, $('version').textContent.split(' ')[0]],
      ['help', '使い方', () => api.help(), '']
    ]]
  ];
  const metaNodes = new Map();
  for (const [title, items] of groups) {
    const section = Element('section', 'settings-group'), list = Element('div', 'settings-group-list');
    for (const [id, name, open, meta] of items) {
      const button = Button('', 'settings-category', open), right = Element('span', 'settings-category-right'), metaNode = Element('span', 'settings-category-meta', meta || '');
      button.dataset.setting = id; metaNodes.set(id, metaNode);
      right.append(metaNode, Icon(id === 'help' ? 'external' : 'chevron')); button.append(Element('span', 'settings-category-label', name), right); list.append(button);
    }
    section.append(Element('h3', 'settings-group-title', title), list); $('settings-sections').append(section);
  }
  const epoch = modalEpoch, meta = (id, text) => { if (epoch === modalEpoch && $('modal').open) metaNodes.get(id).textContent = text; };
  Run(async () => { accounts = await api.accounts(); UpdateAccounts(); meta('bilibili', accounts.bilibili?.loggedIn ? accounts.bilibili.name : '未ログイン'); });
  if (api.sync) void api.sync({ action: 'status' }).then(status => { syncStatus = status; meta('sync', SyncMeta(status)); }).catch(() => {});
}
const SyncMeta = status => status.state === 'blocked' ? '停止中' : status.enabled ? 'オン' : 'オフ';
// 設定の1ページ。中身は、見出しつきのまとまり（SettingsGroup）を並べる。
function SettingsPage(title, ...groups) { const box = Element('div', 'set-page'); box.append(...groups); OpenModal(title, box, null, '', Settings); return box; }
function SettingsGroup(title, ...rows) {
  const section = Element('section', 'set-group'), card = Element('div', 'set-card'); card.append(...rows.filter(Boolean));
  if (title) section.append(Element('h3', 'settings-group-title', title)); section.append(card); return section;
}
function SettingsRow(label, tip, ...nodes) { const row = Element('div', 'set-row'); row.append(Element('span', 'set-label', label)); if (tip) row.append(TipButton(tip)); row.append(...nodes.filter(Boolean)); return row; }
function SettingsPick(label, options, value, change, tip = '') {
  const select = Element('select'); select.setAttribute('aria-label', label);
  for (const [id, text] of options) select.append(new Option(text, id));
  let saved = String(value); select.value = saved;
  select.onchange = () => Run(async () => { const next = select.value; try { await change(next); saved = next; } catch (error) { if (select.value === next) select.value = saved; throw error; } }); // 保存できなかったときは、元へ戻す
  const row = SettingsRow(label, tip, select);
  row.setValue = next => { saved = String(next); select.value = saved; };
  return row;
}
function SettingsInput(label, value, save, { tip = '', type = 'text', placeholder = '', id = '', ...rest } = {}) {
  const input = Element('input', 'set-input'); input.type = type; input.value = value ?? ''; input.placeholder = placeholder; input.setAttribute('aria-label', label); if (id) input.id = id;
  for (const [key, setting] of Object.entries(rest)) input.setAttribute(key, setting);
  // 保存できなかったときは、入力した文字を残したまま、枠の色で知らせる。
  if (save) input.onchange = () => { if (input.reportValidity()) Run(async () => { input.removeAttribute('aria-invalid'); try { await save(type === 'number' ? Number(input.value) : input.value.trim()); } catch (error) { input.setAttribute('aria-invalid', 'true'); throw error; } }); };
  const row = SettingsRow(label, tip, input); row.classList.toggle('wide', type !== 'number'); return row;
}
const SaveSettings = settings => Action({ type: 'settings', settings });
const RowButton = (label, run, className = '') => Button(label, `button secondary ${className}`.trim(), run);
function BilibiliSettings() {
  const name = Element('span', 'set-value'); name.id = 'bili-account-state';
  SettingsPage('bilibili', SettingsGroup('', SettingsRow('アカウント', '', name, RowButton('アカウントを開く', () => Run(() => api.login('bilibili'))))),
    SettingsGroup('', SettingsRow('保存リスト（收藏夹）', '', RowButton('曲を選んで追加', () => { CloseModal(); Favorites(); }))));
  UpdateAccounts(); Run(async () => { accounts = await api.accounts(); UpdateAccounts(); });
}
// ---- プレイリストの同期（設定）。接続先・サインイン・有効化。状態はmainからの 'sync' イベントで更新する。
let syncStatus = null;
function SyncLabel(status) {
  if (!status) return '確認しています…';
  if (status.state === 'blocked') return `停止しています。${status.error}`;
  if (!status.enabled) return status.signedIn ? 'オフ' : '接続先の設定とサインインが必要です。';
  if (status.state === 'syncing') return '同期しています…';
  const waiting = (status.pending ? `未送信 ${status.pending}件。` : '') + (status.conflicts ? `保留 ${status.conflicts}件。` : '');
  if (status.state === 'error') return `同期できませんでした。つながると自動でやり直します。${status.error} ${waiting}`;
  return (status.lastSyncAt ? `最後の同期 ${new Date(status.lastSyncAt).toLocaleString('ja-JP', { month: 'numeric', day: 'numeric', hour: 'numeric', minute: '2-digit' })}` : 'まだ同期していません。') + (waiting ? ` ${waiting}` : '');
}
function PaintSync(status) {
  syncStatus = status;
  if (!$('sync-state') || !$('modal').open) return;
  const on = !!status?.enabled, ready = !!status?.configured, signed = !!status?.signedIn, blocked = !!(status && status.enabled && status.state === 'blocked');
  $('sync-state').textContent = SyncLabel(status); $('sync-state').classList.toggle('warn', blocked || status?.state === 'error');
  $('sync-on').checked = on; $('sync-on').disabled = !on && !signed;
  $('sync-now').disabled = !on || status?.state === 'syncing';
  $('sync-url').disabled = $('sync-key').disabled = $('sync-save').disabled = on;
  $('sync-send').disabled = !ready || !status?.encryption; $('sync-verify').disabled = !ready; $('sync-signout').disabled = !signed || on; $('sync-reset').disabled = on;
  $('sync-extras-notice').textContent = !status || status.encryption ? status?.extrasNotice || '' : 'この環境ではサインイン情報を安全に保存できないため、同期を使えません。';
  $('sync-extras-notice').classList.toggle('hidden', !$('sync-extras-notice').textContent);
  $('sync-blocked').classList.toggle('hidden', !(blocked && status.canUnblock));
  const setup = $('sync-setup-details'); if (!setup.dataset.initialized) { setup.dataset.initialized = '1'; setup.open = !(ready && signed); }
  $('sync-account').textContent = signed ? status.email || 'サインイン済み' : '未設定';
}
function SyncSettings() {
  const call = (command, message) => Run(async () => { const status = await api.sync(command); PaintSync(status); if (message) Toast(message); });
  const status = Element('span', 'set-value'); status.id = 'sync-state'; status.setAttribute('role', 'status');
  // 失敗しても、オンのまま後でやり直す場合と、オンにできない場合がある。どちらかは、main の状態に合わせる。
  const toggle = Switch('この端末を同期する', false, async value => { try { PaintSync(await api.sync({ action: value ? 'enable' : 'disable' })); } catch (error) { Toast(error.message, { error: true }); PaintSync(await api.sync({ action: 'status' })); } }, 'プレイリスト、再生回数、お気に入り、履歴を、Windows版とiPhone版でそろえます。動画・音声のファイルとログイン情報は送りません。止めてもデータは消えません。');
  toggle.querySelector('input').id = 'sync-on';
  const now = RowButton('今すぐ同期', () => call({ action: 'now' }, '同期しました。')); now.id = 'sync-now';
  const notice = Element('p', 'set-note warn hidden'); notice.id = 'sync-extras-notice';
  const blocked = Element('div', 'set-row hidden'); blocked.id = 'sync-blocked';
  const keep = RowButton('この端末の内容に合わせる', () => Confirm(keep, 'サーバーとほかの端末にだけある内容は削除されます。', 'この端末の内容に合わせる', () => call({ action: 'unblock', mode: 'keep' }, '同期しました。')), 'danger');
  blocked.append(RowButton('サーバーの内容に合わせる', () => call({ action: 'unblock', mode: 'restore' }, 'サーバーの内容に合わせました。')), keep);
  const setup = Element('details', 'set-details'); setup.id = 'sync-setup-details';
  const summary = Element('summary', 'set-row'), account = Element('span', 'set-value'); account.id = 'sync-account'; summary.append(Element('span', 'set-label', '接続先とサインイン'), account, Icon('down'));
  const act = (label, id, run) => { const button = RowButton(label, run); button.id = id; return button; };
  const reset = act('接続を初期化', 'sync-reset', () => Confirm(reset, '別の接続先やアカウントへ切り替えるために、同期の紐付けを消します。この端末のプレイリストは変わりません。', '初期化する', () => call({ action: 'reset' }, '初期化しました。')));
  const line = (...buttons) => { const row = Element('div', 'set-row end'); row.append(...buttons); return row; };
  setup.append(summary,
    SettingsInput('Project URL', '', null, { id: 'sync-url', maxlength: 100, placeholder: 'https://xxxx.supabase.co', autocomplete: 'off', spellcheck: 'false' }),
    SettingsInput('公開キー（anon / publishable）', '', null, { id: 'sync-key', maxlength: 4096, autocomplete: 'off', spellcheck: 'false' }),
    Element('p', 'set-note warn', 'service_roleキーとsecretキーは入力しないでください。'),
    line(act('接続先を保存', 'sync-save', () => call({ action: 'configure', url: $('sync-url').value, anonKey: $('sync-key').value }, '接続先を保存しました。'))),
    SettingsInput('メールアドレス', '', null, { id: 'sync-email', type: 'email', maxlength: 200, autocomplete: 'email' }),
    line(act('コードを送る', 'sync-send', () => call({ action: 'send-code', email: $('sync-email').value }, 'メールで届いたコードを入力してください。'))),
    SettingsInput('届いたコード', '', null, { id: 'sync-code', inputmode: 'numeric', maxlength: 10, autocomplete: 'one-time-code' }),
    line(act('サインイン', 'sync-verify', () => call({ action: 'verify', email: $('sync-email').value, code: $('sync-code').value }, 'サインインしました。')), act('サインアウト', 'sync-signout', () => call({ action: 'sign-out' }, 'サインアウトしました。')), reset));
  const setupCard = Element('div', 'set-card'); setupCard.append(setup);
  SettingsPage('同期', SettingsGroup('', toggle, SettingsRow('状態', '', status, now), blocked, notice), setupCard);
  const epoch = modalEpoch;
  Run(async () => { const value = await api.sync({ action: 'status' }); if (epoch !== modalEpoch || !$('sync-url')) return; PaintSync(value); $('sync-email').value = value.email || ''; $('sync-url').value = value.url || ''; });
}
function KeySettings() {
  const keys = window.FavecusKeys, draft = { ...keys.Validate(state.settings.keybindings) }, rows = [], inputs = new Map();
  const paint = () => { for (const [action, input] of inputs) input.value = keys.Display(draft[action]); };
  const save = () => Run(async () => { try { await SaveSettings({ keybindings: keys.Validate(draft) }); } catch (error) { Object.assign(draft, keys.Validate(state.settings.keybindings)); paint(); throw error; } });
  for (const [action, title] of Object.entries(keys.Labels)) {
    const row = SettingsInput(title, '', null, { readonly: '', placeholder: 'なし' }), input = row.querySelector('input'); row.classList.remove('wide'); input.classList.add('key');
    input.onkeydown = event => {
      if (event.key === 'Tab' || event.key === 'Escape') return; event.preventDefault(); event.stopPropagation(); if (event.isComposing) return;
      const value = keys.Stroke(event); if (!value) return;
      const next = { ...draft, [action]: ['Backspace', 'Delete'].includes(value) ? '' : value }; try { keys.Validate(next); } catch (error) { Toast(error.message, { error: true }); return; }
      Object.assign(draft, next); paint(); save();
    };
    inputs.set(action, input); rows.push(row);
  }
  SettingsPage('ショートカットキー', SettingsGroup('欄を選んでキーを押すと変わります。Deleteで外します。', ...rows),
    SettingsGroup('', Switch('キーボードのメディアキーを使う', state.settings.mediaKeysEnabled !== false, value => SaveSettings({ mediaKeysEnabled: value }), 'ほかのアプリを使っているときも、再生・一時停止・次・前・停止を操作できます。'), SettingsRow('最初の設定', '', RowButton('元に戻す', () => { Object.assign(draft, keys.Defaults); paint(); save(); }))));
  paint();
}
function TitleWordsSettings() {
  const input = Element('input', 'set-input'), add = Button('追加', 'button primary', () => Run(submit)), preview = Element('p', 'set-note'), list = Element('div', 'title-word-list'), form = Element('div', 'set-row');
  input.maxLength = 80; input.placeholder = '例：ニコカラ'; input.setAttribute('aria-label', '曲名から消す語句'); form.append(input, TipButton('入力した語句と完全に一致する部分だけを消します。大文字と小文字は区別しません。括弧は、左と右を1つずつ追加してください。200語まで追加できます。'), add);
  SettingsPage('曲名から消す語句', SettingsGroup('', form, preview), list);
  const epoch = modalEpoch, live = () => epoch === modalEpoch && $('modal').open; let busy = false;
  const look = () => {
    const word = input.value.trim().toLowerCase(), hits = word ? state.playlists.flatMap(p => p.entries).filter(e => String(e.title || '').toLowerCase().includes(word)).length : 0;
    preview.textContent = hits ? `${hits}曲の名前が変わります。` : ''; preview.classList.toggle('hidden', !hits);
  };
  const render = () => {
    list.replaceChildren();
    for (const word of state.settings.titleCleanupWords) {
      const chip = Element('div', 'title-word'), remove = Button('', 'icon-button', () => save(state.settings.titleCleanupWords.filter(value => value !== word), false), `${word}を外す`); remove.append(Icon('close')); remove.disabled = busy;
      chip.append(Element('span', '', word), remove); list.append(chip);
    }
    add.disabled = input.disabled = busy; look();
  };
  const save = async (words, undoable = true) => {
    if (busy) return; busy = true;
    const old = [...state.settings.titleCleanupWords], before = new Map(state.playlists.flatMap(p => p.entries.map(e => [`${p.id}:${e.id}`, { playlistId: p.id, entryId: e.id, title: e.title }]))); render();
    try {
      await SaveSettings({ titleCleanupWords: words }); if (!live()) return; input.value = '';
      const changed = []; for (const p of state.playlists) for (const e of p.entries) { const was = before.get(`${p.id}:${e.id}`); if (was && was.title !== e.title) changed.push(was); }
      if (undoable && changed.length) Toast(`${changed.length}曲の名前を変えました。`, { undo: { run: async () => {
        await Action({ type: 'settings', settings: { titleCleanupWords: old } }, { suppressUndo: true });
        for (const item of changed) await Action({ type: 'title', ...item }, { suppressUndo: true });
        if (live()) render();
      } } });
    } finally { busy = false; if (live()) render(); }
  };
  const submit = () => {
    const word = input.value.trim(); if (!word) return input.focus();
    if (state.settings.titleCleanupWords.some(value => value.toLowerCase() === word.toLowerCase())) throw new Error('その語句は追加済みです。');
    return save([...state.settings.titleCleanupWords, word]);
  };
  input.oninput = look; input.onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); Run(submit); } }; render();
}
function ReleaseSettings() {
  SettingsPage('更新', SettingsGroup('', SettingsRow('いまのバージョン', '', Element('span', 'set-value', $('version').textContent.split(' ')[0])),
    SettingsInput('配布先のURL', state.settings.releaseDriveURL || '', value => SaveSettings({ releaseDriveURL: value }), { placeholder: 'https://drive.google.com/drive/folders/…', tip: '案内されたGoogle DriveのフォルダーのURLを入力します。空のときはマイドライブを開きます。' }),
    SettingsRow('新しいバージョン', '新しいPatchをダウンロードし、アプリを終了してから、FavecusPlayerのフォルダーに上書きします。×で閉じても通知領域に残るので、通知領域のアイコンを右クリックして終了してください。', Button('配布先を開く', 'button primary', () => Run(() => api.openRelease())))));
}
function DiscordSettings() {
  const s = state.settings, status = Element('span', 'set-value'); status.id = 'discord-detail';
  const picture = SettingsPick('曲の画像の大きさ', [['small', '小'], ['large', '大']], s.discordThumbnailSize || 'small', value => SaveSettings({ discordThumbnailSize: value }), '大にすると、アプリのアイコンが小さくなります。位置と細かな大きさはDiscordが決めます。');
  const link = Switch('曲の画像を押すと動画を開く', s.discordVideoLink !== false, value => SaveSettings({ discordVideoLink: value }));
  const depend = on => { picture.querySelector('select').disabled = !on; link.querySelector('input').disabled = !on; link.classList.toggle('off', !on); picture.classList.toggle('off', !on); };
  const setup = Element('details', 'set-details'), summary = Element('summary', 'set-row'); summary.append(Element('span', 'set-label', '接続の設定'), Element('span', 'set-value', s.discordClientId ? '設定済み' : '未設定'), Icon('down')); setup.open = !s.discordClientId;
  const links = Element('div', 'set-row end'); links.append(RowButton('Developer Portalを開く', () => Run(() => api.discordPortal())), RowButton('設定の手順', () => Run(() => api.discordGuide())), RowButton('登録する画像を表示', () => Run(() => api.discordImage())));
  setup.append(summary, SettingsInput('Application ID', s.discordClientId, value => SaveSettings({ discordClientId: value }), { inputmode: 'numeric', maxlength: 22, tip: '最初に1回だけ、Developer Portalで自分のアプリを作り、そのIDを入力します。Bot TokenとClient Secretは使いません。' }),
    SettingsInput('画像の名前', s.discordImageKey, value => SaveSettings({ discordImageKey: value }), { maxlength: 64, tip: 'Rich PresenceのArt Assetsに登録した画像と同じ名前にします。' }), links);
  const card = Element('div', 'set-card'); card.append(setup);
  SettingsPage('Discord', SettingsGroup('', Switch('再生中の曲をDiscordに表示する', s.discordEnabled, value => SaveSettings({ discordEnabled: value })), SettingsRow('状態', '', status),
    Switch('一時停止中は表示しない', s.hideWhenPaused, value => SaveSettings({ hideWhenPaused: value }))),
  SettingsGroup('曲の画像', Switch('曲の画像を表示する', s.discordThumbnail !== false, async value => { await SaveSettings({ discordThumbnail: value }); depend(value); }), picture, link), card);
  depend(s.discordThumbnail !== false); UpdateStatus();
}
// 同じフレーズを2回鳴らす。比較用の共通減衰は補正の前後で変えない。
function LevelSample(rate, corrected) {
  const frames = Math.round(rate * 2.4), data = new Float32Array(frames * 2);
  const notes = [392, 493.88, 587.33, 739.99, 659.25, 587.33, 493.88, 440];
  for (const [index, hz] of notes.entries()) {
    const start = Math.round(index * .27 * rate);
    for (let i = start; i < frames; i++) {
      const t = (i - start) / rate, phase = 2 * Math.PI * hz * t;
      const env = Math.min(1, t / .012, (frames - i) / (.1 * rate)) * Math.exp(-4.2 * t);
      data[i] += env * (Math.sin(phase) + .18 * Math.sin(2 * phase) + .24 * Math.sin(phase / 2));
    }
  }
  let sum = 0;
  for (let i = 0; i < frames; i++) sum += data[i] ** 2;
  const rms = Math.sqrt(sum / frames);
  for (const [part, db] of [[1, -10], [0, -26]]) {
    const gain = corrected && db > -60 ? Math.max(.25, Math.min(4, 10 ** ((-16 - db) / 20))) : 1;
    const scale = .32 * 10 ** (db / 20) * gain / rms;
    for (let i = 0; i < frames; i++) data[i + part * frames] = data[i] * scale;
  }
  return data;
}

function SetupLevelSample(find, volume, pause) {
  const before = find('level-before'), after = find('level-after'), stop = find('level-stop'), status = find('level-status');
  let context, generation = 0;
  function finish(message = '') {
    generation++;
    if (context) void context.close().catch(() => {});
    context = null;
    stop.disabled = true;
    status.textContent = message;
  }
  async function play(corrected) {
    finish();
    if (!volume()) { finish('ミュートを解除してから、もう一度押してください。'); return; }
    const id = generation;
    try {
      const ctx = context = new AudioContext();
      const ready = ctx.resume();
      stop.disabled = false;
      const data = LevelSample(24000, corrected);
      const buffer = ctx.createBuffer(1, data.length, 24000);
      buffer.copyToChannel(data, 0);
      const source = ctx.createBufferSource(), master = ctx.createGain();
      source.buffer = buffer;
      master.gain.value = volume();
      source.connect(master).connect(ctx.destination);
      await Promise.all([ready, pause()]);
      if (generation !== id) return;
      status.textContent = (corrected ? 'そろえた後' : 'そろえる前') + 'の音を流しています。';
      source.onended = () => { if (generation === id) finish(); };
      source.start();
    } catch { if (generation === id) finish('流せませんでした。音の出力先を確認してください。'); }
  }
  before.onclick = () => play(false);
  after.onclick = () => play(true);
  stop.onclick = () => finish();
  return finish;
}

function PlaybackSettings() {
  const s = state.settings;
  const output = SettingsPick('音の出力先', [['', '既定のデバイス']], '', async value => { await api.outputSet(value); }, 'オンライン再生は、いつも既定のデバイスから鳴ります。選んだデバイスがつながっていないときも、既定のデバイスで鳴ります。');
  const sample = SettingsRow('聞き比べる', '同じメロディーを、小さい音と大きい音で約5秒流します。再生中の曲は一時停止します。');
  for (const [id, text] of [['level-before', 'そろえる前'], ['level-after', 'そろえた後'], ['level-stop', '停止']]) { const button = RowButton(text, () => {}); button.id = id; sample.append(button); }
  const sampleStatus = Element('p', 'set-note'); sampleStatus.id = 'level-status'; sampleStatus.setAttribute('role', 'status');
  const reset = RowButton('リセット', () => Confirm(reset, 'すべての曲の再生回数を0に戻します。元に戻せません。', 'リセットする', async () => { await api.resetPlayCounts(); Toast('再生回数をリセットしました。'); }));
  SettingsPage('再生',
    SettingsGroup('', SettingsPick('再生するデータ', [['saved', '保存済みを優先'], ['online', 'オンラインを優先']], downloadInfo.preferSaved === false ? 'online' : 'saved', async value => UpdateDownloads(await api.preferSaved(value === 'saved'))), output),
    SettingsGroup('音量', Switch('曲ごとの音量をそろえる', s.volumeLeveling !== false, value => SaveSettings({ volumeLeveling: value })), sample, sampleStatus),
    SettingsGroup('シャッフル', Switch('最近聴いていない曲を優先する', s.weightedShuffle !== false, value => SaveSettings({ weightedShuffle: value }), '再生回数、最後に聴いた日、お気に入りをもとに順番を決めます。同じ曲は、別のリストにあっても1つとして数えます。'), SettingsRow('再生回数', '', reset)));
  $('level-stop').disabled = true;
  const finish = SetupLevelSample($, () => state.settings.volume, () => playback?.paused === false ? api.command('pause') : undefined); cancelModal = async () => finish();
  const epoch = modalEpoch, select = output.querySelector('select');
  Run(async () => {
    const chosen = await api.outputGet(); let names = [];
    try { names = [...new Set((await navigator.mediaDevices.enumerateDevices()).filter(d => d.kind === 'audiooutput' && d.label).map(d => d.label))]; } catch { names = []; }
    if (epoch !== modalEpoch) return;
    for (const name of [...new Set([...(chosen ? [chosen] : []), ...names])]) select.append(new Option(name, name));
    output.setValue(chosen || '');
  });
}
function DisplaySettings() {
  const s = state.settings, width = Element('input'); width.type = 'range'; width.min = 170; width.max = 400; width.value = s.sidebarWidth; width.setAttribute('aria-label', 'プレイリスト欄の幅');
  width.oninput = () => document.body.style.setProperty('--sidebar-width', `${width.value}px`);
  width.onchange = () => Run(async () => {
    const next = Number(width.value);
    try { await SaveSettings({ sidebarWidth: next }); }
    catch (error) { width.value = state.settings.sidebarWidth; document.body.style.setProperty('--sidebar-width', `${width.value}px`); throw error; }
  });
  const minutes = SettingsPick('切り替えるまでの時間', [...new Set([1, 3, 5, 10, 15, 30, 60, s.autoThumbnailMinutes])].sort((a, b) => a - b).map(n => [String(n), `${n}分`]), s.autoThumbnailMinutes, value => SaveSettings({ autoThumbnailMinutes: Number(value) }));
  const depend = on => { minutes.classList.toggle('off', !on); minutes.querySelector('select').disabled = !on; };
  SettingsPage('画面とミニプレイヤー',
    SettingsGroup('画面', SettingsRow('プレイリスト欄の幅', '', width),
      Switch('使っていない間はサムネイル表示にする', s.autoThumbnailEnabled, async value => { await SaveSettings({ autoThumbnailEnabled: value }); depend(value); }, '動画の表示を止めて負荷を減らします。音はそのまま続きます。'), minutes,
      Switch('曲が変わったら通知する', s.trackChangeNotice === true, value => SaveSettings({ trackChangeNotice: value }), '最小化中か、別のアプリを使っているときだけ、音なしで知らせます。')),
    SettingsGroup('ミニプレイヤー', Switch('タスクバーの中に表示する', s.taskbarEmbed, value => SaveSettings({ taskbarEmbed: value }), '画面右上の下向きの矢印で切り替えます。タスクバーに入れられないときは、小さな画面で開きます。'),
      SettingsInput('幅', s.taskbarWidth, value => SaveSettings({ taskbarWidth: value }), { type: 'number', min: 260, max: 520, step: 1, required: '' }),
      SettingsInput('左へずらす量', s.taskbarOffset, value => SaveSettings({ taskbarOffset: value }), { type: 'number', min: 0, max: 1200, step: 1, required: '', tip: '0で通知領域のすぐ左に表示します。次に表示したときから変わります。' }),
      SettingsRow('うまく表示できないとき', '', RowButton('使い方', () => Run(() => api.taskbarGuide())), RowButton('診断の記録', () => Run(() => api.taskbarLog())))));
  depend(s.autoThumbnailEnabled);
}
function DownloadSettings() {
  const s = state.settings, dup = Element('span', 'set-value', '確認中…'), unused = Element('span', 'set-value', '確認中…');
  const size = info => info.count ? `${info.count}件（${DownloadBytes(info.bytes)}）` : 'なし';
  const refresh = async () => {
    const epoch = modalEpoch; let a = null, b = null, c = null;
    try { a = await api.duplicateAudioSummary(); } catch { a = null; } try { b = await api.unusedDownloadsSummary(); } catch { b = null; } try { c = await api.savedSummary({ all: true }); } catch { c = null; }
    if (epoch !== modalEpoch) return;
    dup.textContent = a ? size(a) : '確認できませんでした'; unused.textContent = b ? size(b) : '確認できませんでした'; all.textContent = c ? size(c) : '確認できませんでした'; allButton.disabled = !c?.count; dupButton.disabled = !a?.count; unusedButton.disabled = !b?.count;
  };
  const clean = task => async () => { dupButton.disabled = unusedButton.disabled = true; try { const message = await task(); if (message !== '') Toast(typeof message === 'string' ? message : '削除しました。'); /* 空の文字は、確認の画面で取り消したとき */ UpdateDownloads(await api.downloads()); } finally { await refresh(); } };
  const all = Element('span', 'set-value', '確認中…'), allButton = RowButton('すべて消す', () => RemoveSavedPopup({ all: true }, allButton, { after: refresh }));
  const dupButton = RowButton('削除', () => Confirm(dupButton, '同じ曲の動画が正しく再生できることを確かめてから、音声だけのファイルを削除します。', '音声を削除', clean(() => api.organizeAudio())));
  const unusedButton = RowButton('削除', () => Confirm(unusedButton, '「最近削除」にある曲の分も削除します。その曲を戻したときは、保存し直しが必要です。', '保存データを削除', clean(() => api.organizeUnusedDownloads())));
  dupButton.disabled = unusedButton.disabled = allButton.disabled = true;
  SettingsPage('保存', SettingsGroup('保存するとき',
    Switch('音声と動画を1つのファイルにまとめる', s.mergeAudioVideo !== false, value => SaveSettings({ mergeAudioVideo: value }), '保存済みの音声があれば使い回し、動画の保存が終わると、音声だけのファイルを消します。'),
    Switch('静止画だけの動画は音声で保存する', s.audioForStillVideo !== false, value => SaveSettings({ audioForStillVideo: value }), 'リストの保存と自動保存のときに使います。1曲だけ保存するときは、選んだ形式で保存します。')),
  SettingsGroup('容量を減らす', SettingsRow('動画と重複する音声', '', dup, dupButton), SettingsRow('どのリストにもない保存データ', '', unused, unusedButton), SettingsRow('保存した動画・音声', '', all, allButton)));
  void refresh();
}
function Favorites() {
  const selected = new Map(); let page = 1, hasMore = true, request = 0, destinations;
  OpenModal('bilibiliの保存リストから追加', `<select id="favorite-folders" aria-label="保存リスト（收藏夹）" disabled><option>読み込んでいます…</option></select><p id="favorite-message" class="status-detail"></p><div id="favorite-list" class="favorite-list"></div><div class="favorite-pages"><button id="favorite-prev" type="button" class="button secondary" disabled>前へ</button><span id="favorite-page">1</span><button id="favorite-next" type="button" class="button secondary" disabled>次へ</button></div><div class="settings-actions"><button id="favorite-login" type="button" class="button secondary">ログイン</button><button id="favorite-refresh" type="button" class="button secondary">リストを再取得</button><button id="favorite-official" type="button" class="button secondary">公式の保存リストを開く</button></div>`, async () => {
    if (!selected.size) throw new Error('追加する動画にチェックしてください。');
    return AddSelected({ type: 'add-videos', videos: [...selected].map(([url, title]) => ({ url, title, duration: videoDetails.get(url)?.duration })) }, destinations());
  }, '選択した動画を追加');
  destinations = AddDestinations();
  const videoDetails = new Map();
  const epoch = modalEpoch, active = key => epoch === modalEpoch && request === key && $('modal').open;
  const loadPage = async (targetPage = page) => {
    const id = $('favorite-folders').value, key = ++request;
    $('favorite-message').textContent = '動画を読み込んでいます…'; $('favorite-prev').disabled = true; $('favorite-next').disabled = true;
    try {
      const result = await api.favoriteVideos(id, targetPage);
      if (!active(key)) return;
      page = targetPage; hasMore = result.hasMore;
      $('favorite-list').replaceChildren(); $('favorite-page').textContent = String(page);
      for (const video of result.videos) {
        videoDetails.set(video.url, video);
        const label = Element('label', 'favorite-row'), input = document.createElement('input'); input.type = 'checkbox'; input.checked = selected.has(video.url);
        input.onchange = () => { input.checked ? selected.set(video.url, video.title) : selected.delete(video.url); $('favorite-message').textContent = `${selected.size}本を選択中`; };
        const info = Element('span', '', video.title || video.videoId); info.append(Element('small', '', video.artist)); label.append(input, info); $('favorite-list').append(label);
      }
      $('favorite-message').textContent = result.videos.length ? `${selected.size}本を選択中` : 'このページに追加できる動画はありません。';
    } catch (error) { if (active(key)) $('favorite-message').textContent = `${error.message} リストを取得できない場合は公式画面から動画URLを追加できます。`; }
    finally { if (active(key)) { $('favorite-prev').disabled = page <= 1; $('favorite-next').disabled = !hasMore; } }
  };
  const loadFolders = async () => {
    const key = ++request;
    $('favorite-folders').disabled = true; $('favorite-refresh').disabled = true;
    $('favorite-prev').disabled = true; $('favorite-next').disabled = true; $('favorite-list').replaceChildren();
    try {
      const folders = await api.favoriteFolders(); if (!active(key)) return;
      $('favorite-folders').replaceChildren();
      for (const f of folders) { const option = Element('option', '', `${f.title} (${f.count})`); option.value = f.id; $('favorite-folders').append(option); }
      $('favorite-folders').disabled = !folders.length;
      $('favorite-refresh').disabled = false;
      if (folders.length) { page = 1; hasMore = true; $('favorite-page').textContent = '1'; await loadPage(1); } else $('favorite-message').textContent = '保存リストがありません。';
    } catch (error) { if (active(key)) { $('favorite-message').textContent = error.message; $('favorite-refresh').disabled = false; } }
  };
  $('favorite-folders').onchange = () => { page = 1; hasMore = true; $('favorite-page').textContent = '1'; $('favorite-list').replaceChildren(); void loadPage(1); };
  $('favorite-prev').onclick = () => loadPage(page - 1); $('favorite-next').onclick = () => loadPage(page + 1);
  $('favorite-login').onclick = () => Run(() => api.login('bilibili'));
  $('favorite-official').onclick = () => Run(() => api.login('bilibili', true));
  $('favorite-refresh').onclick = loadFolders; void loadFolders();
}
