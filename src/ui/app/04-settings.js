'use strict';
// 画面（app.js）を、読み込み順に分けたもの：アカウント・設定・同期・各設定の画面。全体は、classic script として順に読み込む（index.html）。
function UpdateAccounts() {
  if ($('browse-bilibili')) { $('browse-bilibili').disabled = !accounts.bilibili?.loggedIn; $('browse-bilibili').title = accounts.bilibili?.loggedIn ? 'アプリ内で動画を検索し、表示中の動画を追加します' : '設定・連携からBilibiliにログインしてください'; }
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
  for (const id of ['transport-volume', 'master-volume']) if ($(id)) $(id).value = percent;
  for (const id of ['transport-volume-value', 'volume-value']) if ($(id)) $(id).textContent = `${percent}%`;
  SetIcon($('mute'), volume === 0 ? 'muted' : 'volume');
  const label = volume === 0 ? 'ミュートを解除' : 'ミュート'; $('mute').title = label; $('mute').setAttribute('aria-label', label); $('mute').setAttribute('aria-pressed', String(volume === 0));
}
function VolumeInput(element) { const volume = Number(element.value) / 100; SyncVolume(volume); Run(() => api.volume(volume)); }
function Settings() {
  OpenModal('設定・連携', `
    <section class="settings-block"><h3>音量</h3>
      <div class="volume-row"><input id="master-volume" type="range" min="0" max="100" step="1" aria-label="アプリの音量"><output id="volume-value" for="master-volume"></output></div>
      <p class="form-note">変更はすぐに反映・保存されます。下部の音量バー・ミニプレイヤーと共通です。</p>
    </section>
    <section class="settings-block"><h3>bilibiliアカウント</h3>
      <div class="account-row"><p id="bili-account-state" class="status-detail">確認しています…</p><div class="settings-actions"><button id="bili-login" type="button" class="button secondary">ログイン・アカウントを開く</button><button id="bili-favorites" type="button" class="button secondary">保存リストから追加</button></div></div>
      <p class="form-note">公式サイトでログインすると、再生画面と保存リストに同じログイン状態を使用します。</p>
    </section>
    <nav id="settings-sections" class="settings-sections" aria-label="設定項目"></nav>`, null);
  const s = state.settings;
  const discordMeta = statuses.discord?.code === 'connected' ? '接続済み' : s.discordEnabled ? '接続待ち' : 'オフ';
  const syncMeta = syncStatus ? (syncStatus.state === 'blocked' ? '停止中' : syncStatus.enabled ? 'オン' : 'オフ') : '';
  const groups = [
    {
      title: '再生・表示',
      items: [
        ['playback', '再生・表示', PlaybackSettings, downloadInfo.preferSaved === false ? 'オンライン優先' : '保存優先'],
        ['downloads', '保存・データ統合', DownloadSettings, s.mergeAudioVideo !== false ? '音声・動画統合 オン' : '統合 オフ'],
        ['shuffle', 'シャッフルの再生回数', ShuffleSettings, s.weightedShuffle !== false ? '優先オン' : '均等'],
        ['output', '出力デバイス', OutputSettings, ''],
        ['autolist', '自動リスト', AutoListSettings, ''],
        ['keys', 'キーコンフィグ', KeySettings, s.mediaKeysEnabled !== false ? 'メディアキー オン' : 'メディアキー オフ'],
        ['taskbar', 'ミニプレイヤー、タスクバー', TaskbarSettings, s.taskbarEmbed ? '埋め込み オン' : '小型画面'],
      ],
    },
    {
      title: 'アカウント・連携',
      items: [
        ['sync', 'プレイリストの同期', SyncSettings, syncMeta],
        ['discord', 'Discordアクティビティ', DiscordSettings, discordMeta],
      ],
    },
    {
      title: 'ライブラリ管理',
      items: [
        ['transfer', 'プレイリストの出力・取り込み', Transfer, ''],
        ['title-words', '自動消去単語設定', TitleWordsSettings, `${(s.titleCleanupWords || []).length}語句`],
        ['audit', 'ライブラリの点検', AuditSettings, ''],
        ['stats', '再生統計', StatsSettings, ''],
        ['trash', '最近削除', TrashSettings, ''],
      ],
    },
    {
      title: 'アプリ・ヘルプ',
      items: [
        ['release', 'バージョン更新', ReleaseSettings, ''],
        ['help', '使い方', () => api.help(), ''],
      ],
    },
  ];
  const metaNodes = new Map();
  for (const group of groups) {
    const section = Element('section', 'settings-group');
    section.append(Element('h4', 'settings-group-title', group.title));
    const list = Element('div', 'settings-group-list');
    for (const [id, name, open, meta] of group.items) {
      const button = Button('', 'settings-category', open);
      button.dataset.setting = id;
      const right = Element('span', 'settings-category-right');
      const metaEl = Element('span', 'settings-category-meta', meta || '');
      metaNodes.set(id, metaEl);
      right.append(metaEl, Element('span', 'settings-category-chevron', '›'));
      button.append(Element('span', 'settings-category-label', name), right);
      list.append(button);
    }
    section.append(list);
    $('settings-sections').append(section);
  }
  const epoch = modalEpoch;
  SyncVolume(state.settings.volume); $('master-volume').oninput = () => VolumeInput($('master-volume'));
  $('bili-login').onclick = () => Run(() => api.login('bilibili'));
  $('bili-favorites').onclick = () => { CloseModal(); Favorites(); };
  UpdateAccounts();
  Run(async () => { accounts = await api.accounts(); UpdateAccounts(); });
  if (api.sync) {
    void api.sync({ action: 'status' }).then(st => {
      syncStatus = st;
      if (epoch !== modalEpoch || !$('modal').open) return;
      const el = metaNodes.get('sync');
      if (el) el.textContent = st.state === 'blocked' ? '停止中' : st.enabled ? 'オン' : 'オフ';
    }).catch(() => {});
  }
  if (api.outputGet) {
    void api.outputGet().then(label => {
      if (epoch !== modalEpoch || !$('modal').open) return;
      const el = metaNodes.get('output');
      if (el) el.textContent = label || '既定';
    }).catch(() => {});
  }
}
async function SaveSettingsSection(settings, expectedEpoch = modalEpoch) {
  if (expectedEpoch !== modalEpoch) return false;
  if (!$('modal-form').reportValidity()) return false;
  const epoch = modalEpoch;
  await Action({ type: 'settings', settings });
  if (epoch === modalEpoch && $('modal').open) { Settings(); Toast('設定を保存しました。'); }
}
// ---- プレイリストの同期（設定）。接続先・サインイン・有効化。状態はmainからの 'sync' イベントで更新する。
let syncStatus = null;
function SyncLabel(status) {
  if (!status) return '確認しています…';
  const when = status.lastSyncAt ? new Date(status.lastSyncAt).toLocaleString('ja-JP') : '未同期';
  const extra = (status.pending ? `・未送信 ${status.pending}件` : '') + (status.conflicts ? `・保留した変更 ${status.conflicts}件` : '');
  if (status.state === 'blocked') return `同期を停止しています：${status.error}`;
  if (!status.enabled) return `同期：オフ${status.signedIn ? `（サインイン済み：${status.email}）` : ''}`;
  if (status.state === 'syncing') return '同期しています…';
  if (status.state === 'error') return `同期に失敗しました：${status.error}（変更は保持しています。つながると自動で再試行します）${extra}`;
  return `同期：オン・最終 ${when}${extra}`;
}
function PaintSync(status) {
  syncStatus = status;
  if (!$('sync-state') || !$('modal').open) return;
  $('sync-state').textContent = SyncLabel(status);
  const on = !!status?.enabled, ready = !!status?.configured, signed = !!status?.signedIn;
  $('sync-url').disabled = $('sync-key').disabled = $('sync-save').disabled = on;
  $('sync-send').disabled = !ready || !status?.encryption; $('sync-verify').disabled = !ready; $('sync-signout').disabled = !signed || on;
  $('sync-enable').disabled = on || !signed; $('sync-disable').disabled = !on; $('sync-reset').disabled = on; $('sync-now').disabled = !on || status?.state === 'syncing';
  $('sync-encryption').classList.toggle('hidden', !status || status.encryption);
  const notice = $('sync-extras-notice');
  if (notice) {
    const text = status?.extrasNotice || '';
    notice.textContent = text;
    notice.classList.toggle('hidden', !text);
  }
  $('sync-blocked').classList.toggle('hidden', !(status && status.enabled && status.state === 'blocked' && status.canUnblock));
  const setupDetails = $('sync-setup-details');
  if (setupDetails && !setupDetails.dataset.userToggled) {
    setupDetails.open = !(ready && signed);
  }
  const setupSummary = $('sync-setup-summary');
  if (setupSummary) {
    setupSummary.textContent = ready && signed
      ? `接続先・サインイン設定（設定済み：${status.email || 'サインイン中'}）`
      : '1. 接続先・2. サインイン設定（初回セットアップ）';
  }
}
function SyncSettings() {
  OpenModal('プレイリストの同期', `
    <p class="form-note">自分のSupabaseプロジェクトを使って、プレイリスト・再生回数・シャッフル設定・お気に入り・履歴をWindows版・iPhone版で同期します。メディアファイルやログイン情報は同期しません。</p>
    <section class="settings-block"><h3>同期の操作・状態</h3>
      <p id="sync-state" class="status-detail" role="status" aria-live="polite"></p>
      <p id="sync-extras-notice" class="status-detail hidden" role="status"></p>
      <p id="sync-encryption" class="status-detail hidden">この環境ではサインイン情報を安全に保存できないため、同期を使えません。</p>
      <div class="settings-actions"><button id="sync-now" type="button" class="button primary">今すぐ同期</button><button id="sync-enable" type="button" class="button secondary">同期を有効にする</button><button id="sync-disable" type="button" class="button secondary">同期を止める</button><button id="sync-reset" type="button" class="button secondary">接続を初期化</button></div>
      <div id="sync-blocked" class="settings-actions hidden"><button id="sync-restore" type="button" class="button primary">サーバーの内容で復元</button><button id="sync-keep" type="button" class="button secondary">この端末の内容を正とする</button></div>
      <p class="form-note">有効化前に現在のlibrary.jsonをバックアップします。止めてもデータは消えません。</p>
    </section>
    <details id="sync-setup-details" class="sync-setup-details" open>
      <summary id="sync-setup-summary">1. 接続先・2. サインイン設定</summary>
      <section class="settings-block"><h3>1. 接続先</h3>
        <label class="field">Project URL<input id="sync-url" maxlength="100" placeholder="https://xxxx.supabase.co" autocomplete="off" spellcheck="false"></label>
        <label class="field">anon（publishable）キー<input id="sync-key" maxlength="4096" autocomplete="off" spellcheck="false"><small>公開してよいキーだけを入力します。service_role・secretキーは使えません。</small></label>
        <div class="settings-actions"><button id="sync-save" type="button" class="button secondary">接続先を保存</button></div>
      </section>
      <section class="settings-block"><h3>2. サインイン（メールのワンタイムコード）</h3>
        <label class="field">メールアドレス<input id="sync-email" type="email" maxlength="200" autocomplete="email"></label>
        <div class="settings-actions"><button id="sync-send" type="button" class="button secondary">コードを送る</button></div>
        <label class="field">届いたコード<input id="sync-code" inputmode="numeric" maxlength="10" autocomplete="one-time-code"></label>
        <div class="settings-actions"><button id="sync-verify" type="button" class="button secondary">サインイン</button><button id="sync-signout" type="button" class="button secondary">サインアウト</button></div>
      </section>
    </details>`, null, '保存', Settings);
  const setupDetails = $('sync-setup-details');
  setupDetails?.addEventListener('toggle', () => { if (setupDetails.dataset.initialized) setupDetails.dataset.userToggled = '1'; });
  const call = (command, message) => Run(async () => { const status = await api.sync(command); PaintSync(status); if (message) Toast(message); });
  $('sync-save').onclick = () => call({ action: 'configure', url: $('sync-url').value, anonKey: $('sync-key').value }, '接続先を保存しました。');
  $('sync-send').onclick = () => call({ action: 'send-code', email: $('sync-email').value }, 'コードをメールで送りました。届いた数字を入力してください。');
  $('sync-verify').onclick = () => call({ action: 'verify', email: $('sync-email').value, code: $('sync-code').value }, 'サインインしました。');
  $('sync-signout').onclick = () => call({ action: 'sign-out' }, 'サインアウトしました。');
  $('sync-enable').onclick = () => call({ action: 'enable' }, '同期を有効にしました。');
  $('sync-disable').onclick = () => call({ action: 'disable' }, '同期を止めました。');
  $('sync-restore').onclick = () => call({ action: 'unblock', mode: 'restore' }, '同期した内容で復元しました。');
  $('sync-keep').onclick = () => OpenModal('この端末の内容を正とする', '<p class="form-note">この端末の内容を正として同期します。サーバーと他の端末にある、この端末にない内容は削除されます。よろしいですか？</p>', async () => { await call({ action: 'unblock', mode: 'keep' }, '同期しました。'); SyncSettings(); return false; }, '実行する', SyncSettings);
  $('sync-reset').onclick = () => OpenModal('接続を初期化', '<p class="form-note">別のプロジェクト・アカウントへ切り替えるため、同期の紐付けを初期化します。手元のプレイリストは変わりません。よろしいですか？</p>', async () => { await call({ action: 'reset' }, '初期化しました。'); SyncSettings(); return false; }, '初期化する', SyncSettings);
  $('sync-now').onclick = () => call({ action: 'now' }, '同期しました。');
  const epoch = modalEpoch;
  Run(async () => {
    const status = await api.sync({ action: 'status' });
    PaintSync(status);
    if (epoch !== modalEpoch || !$('sync-email') || !$('sync-url')) return;
    if (setupDetails) setupDetails.dataset.initialized = '1';
    $('sync-email').value = status.email || ''; $('sync-url').value = status.url || '';
  });
}
function KeySettings() {
  const keys = window.FavecusKeys, draft = { ...keys.Validate(state.settings.keybindings) }, inputs = new Map();
  const save = () => SaveSettingsSection({ keybindings: keys.Validate(draft), mediaKeysEnabled: $('media-keys-enabled').checked });
  OpenModal('キーコンフィグ', '<p class="form-note">欄を選択して使用するキーを押してください。修飾キーとの組み合わせも使えます。Backspace・Deleteで解除します。アプリが前面のときだけ有効で、入力欄・設定画面では再生キーを動作させません。</p><div id="keybinding-fields"></div><button id="keybinding-reset" class="button secondary" type="button">初期設定に戻す</button><label class="check-row"><input id="media-keys-enabled" type="checkbox">キーボードのメディアキーを使う（再生・一時停止・次・前・停止）</label><p class="form-note">オンにすると、アプリが前面にないときもキーボードのメディアキーで操作できます。他のアプリで使いたいときはオフにしてください。</p>', save, '保存して戻る', Settings);
  $('media-keys-enabled').checked = state.settings.mediaKeysEnabled !== false;
  const paint = () => { for (const [action, input] of inputs) input.value = keys.Display(draft[action]); };
  for (const [action, title] of Object.entries(keys.Labels)) {
    const label = Element('label', 'keybinding-row', title), input = Element('input'); input.type = 'text'; input.readOnly = true; input.setAttribute('aria-label', title);
    input.onkeydown = event => { if (event.key === 'Tab' || event.key === 'Escape') return; event.preventDefault(); event.stopPropagation(); if (event.isComposing) return; const value = keys.Stroke(event); if (!value) return; draft[action] = ['Backspace', 'Delete'].includes(value) ? '' : value; paint(); };
    label.append(input); $('keybinding-fields').append(label); inputs.set(action, input);
  }
  $('keybinding-reset').onclick = () => { Object.assign(draft, keys.Defaults); paint(); }; paint();
}
function TitleWordsSettings() {
  OpenModal('自動消去単語設定', `
    <p class="form-note">登録した語句全体に一致する部分を、曲名から取り除きます。英字の大文字・小文字は区別しません。例えば「ニコカラ」を登録しても「ニ」「コ」など1文字ずつは消しません。</p>
    <label class="field">自動消去する語句<input id="title-word-input" maxlength="80" placeholder="例：ニコカラ、純k投屏（1回に1語句）"><small>括弧は [ と ] のように、左右を1つずつ登録します。括弧の中身は残ります。最大200語句。</small></label>
    <p id="title-word-preview" class="form-note"></p>
    <button id="title-word-add" type="button" class="button primary">単語を追加</button>
    <p id="title-word-count" class="status-detail"></p><div id="title-word-list" class="title-word-list"></div>
    <p class="form-note">追加・削除はすぐに保存します。追加した語句は既存プレイリストにも適用され、直後は通知の「元に戻す」で取り消せます。</p>`, null, '保存', Settings);
  const epoch = modalEpoch; let busy = false;
  const updatePreview = () => {
    const preview = $('title-word-preview'); if (!preview) return;
    const word = $('title-word-input')?.value?.trim() || '';
    if (!word) { preview.textContent = ''; return; }
    const lower = word.toLowerCase();
    const hits = state.playlists.flatMap(p => p.entries).filter(e => String(e.title || '').toLowerCase().includes(lower)).length;
    preview.textContent = hits ? `現在のライブラリで ${hits} 件の曲名に一致します（追加後すぐ「元に戻す」可能）。` : '現在のライブラリの既存曲名には一致しません。';
  };
  const render = () => {
    $('title-word-list').replaceChildren();
    const words = state.settings.titleCleanupWords;
    $('title-word-count').textContent = `${words.length} / 200語句を登録中`;
    for (const word of words) {
      const chip = Element('div', 'title-word'); chip.append(Element('span', '', word));
      const remove = Button('×', 'icon-button', () => save(state.settings.titleCleanupWords.filter(value => value !== word), false), `${word}を自動消去の対象から外す`);
      remove.disabled = busy; chip.append(remove); $('title-word-list').append(chip);
    }
    $('title-word-add').disabled = busy; $('title-word-input').disabled = busy;
    updatePreview();
  };
  const save = async (words, allowUndo = true) => {
    if (busy) return; busy = true;
    const prevWords = [...state.settings.titleCleanupWords];
    const before = new Map(state.playlists.flatMap(p => p.entries.map(e => [`${p.id}:${e.id}`, { playlistId: p.id, entryId: e.id, title: e.title }])));
    render();
    try {
      await Action({ type: 'settings', settings: { titleCleanupWords: words } });
      if (epoch !== modalEpoch || !$('modal').open) return;
      $('title-word-input').value = '';
      const changed = [];
      for (const p of state.playlists) for (const e of p.entries) {
        const old = before.get(`${p.id}:${e.id}`);
        if (old && old.title !== e.title) changed.push(old);
      }
      const msg = `語句を保存しました。${changed.length ? `既存の曲名${changed.length}件を整理しました。` : ''}`;
      if (allowUndo && changed.length) {
        Toast(msg, { undo: { run: async () => {
          await Action({ type: 'settings', settings: { titleCleanupWords: prevWords } }, { suppressUndo: true });
          for (const item of changed) {
            await Action({ type: 'title', playlistId: item.playlistId, entryId: item.entryId, title: item.title }, { suppressUndo: true });
          }
          if (epoch === modalEpoch && $('modal').open) render();
        } } });
      } else {
        Toast(msg);
      }
    } finally { busy = false; if (epoch === modalEpoch && $('modal').open) render(); }
  };
  const add = () => {
    const word = $('title-word-input').value.trim();
    if (!word) throw new Error('自動消去する語句を入力してください。');
    if (state.settings.titleCleanupWords.some(value => value.toLowerCase() === word.toLowerCase())) throw new Error('その語句は登録済みです。');
    return save([...state.settings.titleCleanupWords, word], true);
  };
  $('title-word-add').onclick = () => Run(add);
  $('title-word-input').oninput = updatePreview;
  $('title-word-input').onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); Run(add); } };
  render();
}
function ReleaseSettings() {
  const save = () => SaveSettingsSection({ releaseDriveURL: $('release-drive-url').value.trim() });
  OpenModal('バージョン更新', '<label class="field">Google Driveの配布先<input id="release-drive-url" placeholder="https://drive.google.com/drive/folders/..."><small>配信元から案内されたフォルダーURLを指定してください。未設定の場合はマイドライブを開きます。</small></label><div class="settings-actions"><button id="release-open" type="button" class="button primary">Google Driveを開く ↗</button></div><p class="form-note">配布先のファイル名でバージョンを確認し、Patchを取得してください。アプリを終了（×ボタンでは通知領域に残るため、通知領域のアイコンを右クリックして「終了」）してから、既存のFavecusPlayerフォルダーへ適用します。</p>', save, '保存して戻る', Settings);
  $('release-drive-url').value = state.settings.releaseDriveURL || '';
  $('release-open').onclick = () => Run(async () => { await Action({ type: 'settings', settings: { releaseDriveURL: $('release-drive-url').value.trim() } }); await api.openRelease(); });
}
function DiscordSettings() {
  const s = state.settings;
  const save = () => SaveSettingsSection({ discordEnabled: $('discord-enabled').checked, discordClientId: $('discord-id').value.trim(), discordImageKey: $('discord-image-key').value.trim(), hideWhenPaused: $('hide-paused').checked, discordThumbnail: $('discord-thumbnail').checked, discordVideoLink: $('discord-video-link').checked, discordThumbnailSize: $('discord-size').value });
  OpenModal('Discordアクティビティ', `
    <p class="form-note">音楽アクティビティとして、メンバー一覧にも曲名を表示します。</p>
    <label class="check-row"><input id="discord-enabled" type="checkbox">Discordに再生中の内容を表示する</label>
    <label class="field">Application ID<input id="discord-id" inputmode="numeric" maxlength="22" placeholder="Developer PortalのApplication ID"><small>初回のみ、自分のDiscord Applicationを作成してIDを入力します。Bot TokenやClient Secretは使用しません。</small></label>
    <label class="field">Rich Presenceの画像名<input id="discord-image-key" maxlength="64" placeholder="favecus_player_music"><small>Rich Presence → Art Assetsに音楽アイコンを登録し、画像名を一致させます。General InformationのApp Iconとは別の設定です。</small></label>
    <label class="check-row"><input id="discord-thumbnail" type="checkbox">楽曲のサムネイルを表示</label>
    <label class="field">楽曲アイコンのサイズ<select id="discord-size"><option value="small">小：補助画像（アプリアイコンを大きく表示）</option><option value="large">大：メイン画像（アプリアイコンを補助表示）</option></select><small>アプリの登録アイコン自体は変更しません。</small></label>
    <p class="form-note">表示位置と細かな大きさはDiscord側で決まります。</p>
    <label class="check-row"><input id="discord-video-link" type="checkbox">楽曲アイコンを押すと動画を開く</label><p class="form-note">楽曲の画像だけに動画リンクを設定します。曲名・アプリアイコンには設定しません。</p><label class="check-row"><input id="hide-paused" type="checkbox">一時停止中はアクティビティを非表示</label>
    <p class="form-note">オフにすると停止位置 / 総再生時間を文字で表示します。</p>
    <div class="settings-actions"><button type="button" id="portal-button" class="button secondary">Developer Portalを開く ↗</button><button type="button" id="discord-guide-button" class="button secondary">画像の設定手順</button><button type="button" id="discord-image-button" class="button secondary">登録するPNGを表示</button></div><p id="discord-detail" class="status-detail"></p>`, save, '保存して戻る', Settings);
  $('discord-size').value = s.discordThumbnailSize || 'small';
  const imageOptions = () => { $('discord-size').disabled = !$('discord-thumbnail').checked; $('discord-video-link').disabled = !$('discord-thumbnail').checked; };
  $('discord-thumbnail').onchange = imageOptions;
  $('discord-thumbnail').checked = s.discordThumbnail !== false; $('discord-video-link').checked = s.discordVideoLink !== false; imageOptions();
  $('discord-enabled').checked = s.discordEnabled; $('discord-id').value = s.discordClientId; $('hide-paused').checked = s.hideWhenPaused; $('discord-image-key').value = s.discordImageKey;
  $('portal-button').onclick = () => Run(() => api.discordPortal());
  $('discord-guide-button').onclick = () => Run(() => api.discordGuide());
  $('discord-image-button').onclick = () => Run(() => api.discordImage()); UpdateStatus();
}
function TaskbarSettings() {
  const s = state.settings;
  const save = () => SaveSettingsSection({ taskbarEmbed: $('taskbar-embed').checked, taskbarWidth: Number($('taskbar-width').value), taskbarOffset: Number($('taskbar-offset').value) });
  OpenModal('ミニプレイヤー、タスクバー', `
    <label class="check-row"><input id="taskbar-embed" type="checkbox">タスクバー内部への埋め込みを試す（Windows用）</label>
    <p class="form-note">右上の下向き矢印から、プライマリーモニターの横向きタスクバーへ表示します。接続できない場合は従来の小型画面を開きます。</p>
    <label class="field">表示の幅<input id="taskbar-width" type="number" min="260" max="520" step="1" required><small>260〜520。アイコンと重なる場合は小さくします。</small></label>
    <label class="field">左へ移動する量<input id="taskbar-offset" type="number" min="0" max="1200" step="1" required><small>0で通知領域のすぐ左。保存後、下向き矢印から表示し直すと反映されます。</small></label>
    <p id="taskbar-detail" class="status-detail"></p><div class="settings-actions"><button id="taskbar-guide" type="button" class="button secondary">埋め込みの使い方</button><button id="taskbar-log" type="button" class="button secondary">埋め込みの診断記録を開く</button></div>`, save, '保存して戻る', Settings);
  $('taskbar-embed').checked = s.taskbarEmbed; $('taskbar-width').value = s.taskbarWidth; $('taskbar-offset').value = s.taskbarOffset;
  $('taskbar-log').onclick = () => Run(() => api.taskbarLog());
  $('taskbar-guide').onclick = () => Run(() => api.taskbarGuide()); UpdateStatus();
}
function ShuffleSettings() {
  const save = () => SaveSettingsSection({ weightedShuffle: $('weighted-shuffle').checked });
  OpenModal('シャッフルの再生回数', '<label class="check-row"><input id="weighted-shuffle" type="checkbox">最近聴いていない曲を優先する</label><p class="form-note">通常再生も含め、実際に3秒以上再生した回数を曲単位で保存します。同じ動画URL・パートや同じ保存ファイルは、別のリストでも共通の回数です。直近に再生した曲や手動で飛ばした曲は後ろに回りやすくなります。お気に入りと再生回数も考慮します。</p><button type="button" id="reset-play-counts" class="button secondary">再生回数をリセット</button><p class="form-note">リセットは次にシャッフルを開始すると反映されます。現在の再生予定は変更しません。</p>', save, '保存して戻る', Settings);
  $('weighted-shuffle').checked = state.settings.weightedShuffle !== false;
  $('reset-play-counts').onclick = () => OpenModal('再生回数をリセット', '<p class="form-note">全楽曲の再生回数を0に戻します。プレイリストや保存ファイルは残ります。</p>', async () => { const epoch = modalEpoch; await api.resetPlayCounts(); Toast('再生回数をリセットしました。'); if (epoch === modalEpoch && $('modal').open) { ShuffleSettings(); return false; } }, 'リセットする', ShuffleSettings);
}
// 同じフレーズを2回鳴らす。比較用の共通減衰は補正の前後で変えない。
function LevelSample(rate, corrected, firstDb = -26) {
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
  for (const [part, db] of [[1, -10], [0, firstDb]]) {
    const gain = corrected && db > -60 ? Math.max(.25, Math.min(4, 10 ** ((-16 - db) / 20))) : 1;
    const scale = .32 * 10 ** (db / 20) * gain / rms;
    for (let i = 0; i < frames; i++) data[i + part * frames] = data[i] * scale;
  }
  return data;
}

function SetupLevelSample(find, volume, pause, firstDb = () => -26) {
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
    if (!volume()) { finish('ミュートを解除すると試聴できます。'); return; }
    const id = generation;
    try {
      const ctx = context = new AudioContext();
      const ready = ctx.resume();
      stop.disabled = false;
      const db = firstDb();
      const data = LevelSample(24000, corrected, db);
      const buffer = ctx.createBuffer(1, data.length, 24000);
      buffer.copyToChannel(data, 0);
      const source = ctx.createBufferSource(), master = ctx.createGain();
      source.buffer = buffer;
      master.gain.value = volume();
      source.connect(master).connect(ctx.destination);
      await Promise.all([ready, pause()]);
      if (generation !== id) return;
      status.textContent = (corrected ? '補正後' : '補正前') + 'を再生中　' + db + ' → −10 dBFS（元音量）';
      source.onended = () => { if (generation === id) finish(); };
      source.start();
    } catch { if (generation === id) finish('試聴できませんでした。音声出力を確認してください。'); }
  }
  before.onclick = () => play(false);
  after.onclick = () => play(true);
  stop.onclick = () => finish();
  return finish;
}

function PlaybackSettings() {
  const s = state.settings;
  const save = async () => {
    if (!$('modal-form').reportValidity()) return false;
    const epoch = modalEpoch, settings = { volumeLeveling: $('volume-leveling').checked, trackChangeNotice: $('track-change-notice').checked, autoThumbnailEnabled: $('auto-thumbnail').checked, autoThumbnailMinutes: Number($('auto-thumbnail-minutes').value) };
    UpdateDownloads(await api.preferSaved($('playback-source').value === 'saved'));
    return SaveSettingsSection(settings, epoch);
  };
  OpenModal('再生・表示', `
    <label class="field">再生するデータの優先<select id="playback-source"><option value="saved">保存済みの動画・音声を優先</option><option value="online">オンラインを優先</option></select><small>保存済みを優先すると、対応するファイルがある曲はPCから再生します。変更は次の曲の読み込みから反映します。</small></label>
    <label class="field">プレイリスト欄の幅<input id="sidebar-width" type="range" min="170" max="400" step="1"><output id="sidebar-width-value"></output><small>変更はすぐに反映・保存されます。</small></label>
    <label class="check-row"><input id="volume-leveling" type="checkbox">曲ごとの音量差を自動で揃える（小さい曲を上げ、大きい曲を下げます）</label>
    <p class="form-note">保存曲はダウンロード時に測定します。未保存の曲は音声を解析できる場合に再生中に調整します。</p>
    <p class="form-note">同じメロディーを小さく、大きくの順に流します（約5秒）。試聴すると再生中の曲は一時停止します。</p>
    <div class="settings-actions"><button type="button" class="button secondary" id="level-before">▶ 補正前</button><button type="button" class="button secondary" id="level-after">▶ 補正後</button><button type="button" class="button secondary" id="level-stop" disabled>停止</button></div>
    <div class="form-note" role="status" id="level-status"></div>
    <label class="check-row"><input id="track-change-notice" type="checkbox">バックグラウンド再生中に曲が変わったらデスクトップ通知する（音なし）</label>
    <p class="form-note">最小化・トレイ格納中や別アプリ操作中に次の曲へ移ったときだけ通知します。</p>
    <label class="check-row"><input id="auto-thumbnail" type="checkbox">アプリを前面で使っていない間は、自動で曲モードにする</label>
    <label class="field">切り替えまでの時間（分）<input id="auto-thumbnail-minutes" type="number" min="1" max="120" step="1" required><small>初期値5分。音声と再生位置を保ったまま切り替え、「動画」で戻せます。</small></label>`, save, '保存して戻る', Settings);
  $('playback-source').value = downloadInfo.preferSaved === false ? 'online' : 'saved';
  $('volume-leveling').checked = s.volumeLeveling !== false;
  const finishSample = SetupLevelSample($, () => state.settings.volume, () => playback?.paused === false ? api.command('pause') : undefined);
  cancelModal = async () => finishSample();
  $('track-change-notice').checked = s.trackChangeNotice === true;
  $('sidebar-width').value = s.sidebarWidth; $('sidebar-width-value').textContent = `${s.sidebarWidth}px`;
  $('sidebar-width').oninput = () => { const width = Number($('sidebar-width').value); $('sidebar-width-value').textContent = `${width}px`; document.body.style.setProperty('--sidebar-width', `${width}px`); };
  $('sidebar-width').onchange = () => { const width = Number($('sidebar-width').value); Run(() => Action({ type: 'settings', settings: { sidebarWidth: width } })); };
  $('auto-thumbnail').checked = s.autoThumbnailEnabled; $('auto-thumbnail-minutes').value = s.autoThumbnailMinutes;
}
function DownloadSettings() {
  const s = state.settings;
  const save = () => SaveSettingsSection({ mergeAudioVideo: $('merge-audio-video').checked, audioForStillVideo: $('audio-for-still-video').checked });
  OpenModal('保存・データ統合', `
    <section class="settings-block"><h3>音声と動画のデータ統合</h3>
      <label class="check-row"><input id="merge-audio-video" type="checkbox">音声と動画のデータを統合する</label>
      <p class="form-note">オンにすると、動画をダウンロードするときに保存済みの音声（M4A）があれば再利用して通信量を抑え、動画保存の完了後に重複する単独音声を自動で整理します。動画のみの保存でも曲モードやバックグラウンド再生時は動画内の音声を再生します。</p>
    </section>
    <section class="settings-block"><h3>1枚絵（静止画）動画の判別</h3>
      <label class="check-row"><input id="audio-for-still-video" type="checkbox">動画保存時に完全な1枚絵のみの動画は音声のみで保存する（既定）</label>
      <p class="form-note">プレイリスト単位の動画保存や自動動画保存で、サウンドトラック等の静止画のみの動画を自動判別して音声（M4A）で保存し容量を抑えます。1曲指定の個別ダウンロードでは常に指定どおり動画で保存できます。</p>
    </section>
    <section class="settings-block"><h3>保存済みの重複音声を削除して容量を軽くする</h3>
      <p id="settings-dup-status" class="status-detail" role="status" aria-live="polite">重複候補を確認しています…</p>
      <div class="settings-actions"><button type="button" class="button secondary" id="settings-organize-audio">重複する音声を削除して軽量化</button></div>
      <p class="form-note">すでに動画と音声の両方が保存されている曲について、動画ファイルに破損のない映像・音声が含まれることをFFmpegで確認できた場合のみ単独音声を削除します。再生中のファイルや破損の疑いがある場合は削除しません。</p>
    </section>
    <section class="settings-block"><h3>どのリストにもない保存データを整理</h3>
      <p id="settings-unused-status" class="status-detail" role="status" aria-live="polite">保存データを確認しています…</p>
      <div class="settings-actions"><button type="button" class="button secondary" id="settings-organize-unused">どのリストにもない保存データを整理</button></div>
      <p class="form-note">リストから外した曲や、削除したプレイリストの曲の動画・音声を探して削除します。外した曲の保存データは「最近削除」から戻せるように残り、保管期限の後に自動で整理されます。このボタンでは、その分も含めて今すぐ整理します（戻した曲は保存し直しが必要です）。アプリの保存記録にないファイルには触れません。</p>
    </section>`, save, '保存して戻る', Settings);
  $('merge-audio-video').checked = s.mergeAudioVideo !== false;
  $('audio-for-still-video').checked = s.audioForStillVideo !== false;
  const epoch = modalEpoch;
  const refreshSummary = async () => {
    const status = $('settings-dup-status'), btn = $('settings-organize-audio');
    if (!status || !api.duplicateAudioSummary) {
      if (status) status.textContent = '動画と音声の両方がある曲の単独音声を安全に確認して整理します。';
      return;
    }
    try {
      const info = await api.duplicateAudioSummary();
      if (epoch !== modalEpoch || !$('modal').open) return;
      status.textContent = info.count > 0
        ? `重複音声の候補：${info.count}件（最大 約${DownloadBytes(info.bytes)} を削減可能）`
        : '重複している保存音声はありません。';
    } catch {
      if (epoch === modalEpoch && $('modal').open) status.textContent = '重複候補を確認できませんでした。';
    }
  };
  $('settings-organize-audio').onclick = () => Run(async () => {
    const btn = $('settings-organize-audio');
    btn.disabled = true; btn.textContent = '確認・整理中…';
    try {
      const message = await api.organizeAudio();
      if (message) Toast(message);
      if (epoch === modalEpoch && $('modal').open) {
        UpdateDownloads(await api.downloads());
        await refreshSummary();
      }
    } finally {
      if (epoch === modalEpoch && $('modal').open && $('settings-organize-audio')) {
        $('settings-organize-audio').disabled = false;
        $('settings-organize-audio').textContent = '重複する音声を削除して軽量化';
        await refreshSummary();
      }
    }
  });
  void refreshSummary();
  const current = () => epoch === modalEpoch && $('modal').open && $('settings-unused-status');
  const refreshUnused = async () => {
    let text;
    try {
      const info = await api.unusedDownloadsSummary();
      text = info.count > 0 ? `どのリストにもない保存データ：${info.count}件（約${DownloadBytes(info.bytes)}）${info.held ? `・うち使用中 ${info.held}件` : ''}` : 'どのリストにもない保存データはありません。';
    } catch (error) { text = error.message; }
    if (current()) $('settings-unused-status').textContent = text;
  };
  $('settings-organize-unused').onclick = () => Run(async () => {
    const button = $('settings-organize-unused');
    button.disabled = true; button.textContent = '確認・整理中…';
    try {
      const message = await api.organizeUnusedDownloads();
      if (message) Toast(message);
      if (current()) UpdateDownloads(await api.downloads());
    } finally {
      button.disabled = false; button.textContent = 'どのリストにもない保存データを整理';
      if (current()) await refreshUnused();
    }
  });
  void refreshUnused();
}
function Favorites() {
  const selected = new Map(); let page = 1, hasMore = true, request = 0, destinations;
  OpenModal('Bilibiliの保存リストから追加', `<p class="form-note">ログインしたアカウントの「收藏夹」から、追加したい動画を選べます。</p><select id="favorite-folders" aria-label="保存リスト" disabled><option>読み込んでいます…</option></select><p id="favorite-message" class="status-detail"></p><div id="favorite-list" class="favorite-list"></div><div class="favorite-pages"><button id="favorite-prev" type="button" class="button secondary" disabled>前へ</button><span id="favorite-page">1</span><button id="favorite-next" type="button" class="button secondary" disabled>次へ</button></div><div class="settings-actions"><button id="favorite-login" type="button" class="button secondary">ログイン</button><button id="favorite-refresh" type="button" class="button secondary">リストを再取得</button><button id="favorite-official" type="button" class="button secondary">公式の保存リストを開く</button></div>`, async () => {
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
