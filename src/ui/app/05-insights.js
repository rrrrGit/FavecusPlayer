'use strict';
// 画面（app.js）を、読み込み順に分けたもの：自動リストの設定・再生統計・再生履歴。全体は、classic script として順に読み込む（index.html）。
// 設定の画面（04-settings.js）から開く。規則と保存は main 側（core/library/auto-list-settings.cjs・play-history.cjs・play-ledger.cjs の Stats）。

const AUTO_LIMIT_CHOICES = [10, 20, 50, 100, 200, 500], AUTO_MIN_CHOICES = [1, 2, 3, 5, 10], AUTO_DAYS_CHOICES = [0, 7, 30, 90, 365];

function AutoListSettings() {
  Run(async () => {
    const epoch = modalEpoch, settings = await api.autoListSettings(); if (epoch !== modalEpoch) return;
    const save = async value => { await api.autoListSettings(value); RenderAutoLists(); };
    const limits = AUTO_LIST_KINDS.map(({ kind, title }) => SettingsPick(title, AUTO_LIMIT_CHOICES.map(n => [String(n), `${n}曲まで`]), settings.limits[kind], value => save({ limits: { ...settings.limits, [kind]: Number(value) } }).then(() => { settings.limits[kind] = Number(value); })));
    const clear = RowButton('履歴を消す', () => Confirm(clear, '「最近聴いた曲」が空になります。再生回数は変わりません。元に戻せません。', '履歴を消す', async () => { await api.clearHistory(); Toast('再生履歴を消しました。'); RenderAutoLists(); }));
    SettingsPage('自動リスト', SettingsGroup('ホームに出す曲の数（このPCだけ）', ...limits),
      SettingsGroup('条件', SettingsPick('「よく聴く曲」に入る回数', AUTO_MIN_CHOICES.map(n => [String(n), `${n}回以上`]), settings.frequentMin, value => save({ frequentMin: Number(value) })),
        SettingsPick('「最近追加した曲」の期間', AUTO_DAYS_CHOICES.map(n => [String(n), n ? `${n}日以内` : 'すべて']), settings.recentDays, value => save({ recentDays: Number(value) }))),
      SettingsGroup('', SettingsRow('再生履歴', '', clear), SettingsRow('最初の設定', '', RowButton('元に戻す', async () => { await save({ limits: { frequent: 50, recent: 50, unplayed: 50, favorites: 50, history: 50 }, frequentMin: 1, recentDays: 0 }); AutoListSettings(); }))));
  });
}
// 自動リストのカードを、設定の変更のあとに作り直す（ホームを開いているとき）。
function RenderAutoLists() { if (!$('home').classList.contains('hidden')) RenderHome(); }

function FormatPlayDuration(totalSeconds) {
  const s = Math.max(0, Math.floor(Number.isFinite(totalSeconds) ? totalSeconds : 0));
  if (s === 0) return '0分';
  if (s < 60) return `${s}秒`;
  const minutes = Math.floor(s / 60), hours = Math.floor(minutes / 60), rem = minutes % 60;
  if (hours === 0) return `${minutes}分`;
  return rem > 0 ? `${hours}時間${rem}分` : `${hours}時間`;
}

function StatsSettings() {
  Run(async () => {
    const epoch = modalEpoch, stats = await api.stats(); if (epoch !== modalEpoch) return;
    const totals = Element('div', 'stat-totals');
    for (const [value, label] of [[`${stats.total.toLocaleString('ja-JP')}回`, '再生した回数'], [FormatPlayDuration(stats.totalSeconds || 0), 'このPCで聴いた時間']]) { const item = Element('div'); item.append(Element('strong', '', value), Element('span', '', label)); totals.append(item); }
    const chart = Element('div', 'stat-chart'), detail = Element('p', 'stat-detail');
    const draw = key => {
      chart.replaceChildren(); const text = m => key === 'plays' ? `${m.plays || 0}回` : FormatPlayDuration(m.seconds || 0), peak = Math.max(1, ...stats.months.map(m => m[key] || 0));
      const say = m => { const [year, month] = String(m.month).split('-'); detail.textContent = `${year}年${Number(month)}月　${text(m)}`; };
      for (const m of stats.months) {
        const column = Element('button', 'stat-month'), bar = Element('i'); column.type = 'button'; bar.style.height = `${m[key] ? Math.max(3, Math.round(m[key] / peak * 100)) : 0}px`;
        column.setAttribute('aria-label', `${m.month} ${text(m)}`); column.onpointerenter = column.onfocus = column.onclick = () => say(m); column.append(bar, Element('span', '', String(Number(String(m.month).split('-')[1])))); chart.append(column);
      }
      if (stats.months.length) say(stats.months.at(-1));
    };
    const songs = Element('ol', 'stat-top'), list = key => {
      const items = key === 'month' ? stats.thisMonthTop : stats.top; songs.replaceChildren();
      if (!items.length) songs.append(Element('li', 'set-note', 'まだ記録がありません。'));
      items.forEach((item, index) => { const li = Element('li'); li.append(Element('span', 'stat-rank', String(index + 1)), Element('span', 'stat-title', item.title), Element('span', 'stat-value', `${item.count}回`)); songs.append(li); });
    };
    const head = (title, chips) => { const row = Element('div', 'stat-head'); row.append(Element('h3', '', title), chips); return row; };
    SettingsPage('再生の記録', totals, head('月ごと（最近12か月）', Chips('グラフの内容', [['plays', '回数'], ['seconds', '時間']], 'plays', draw)), detail, chart,
      head('よく聴いた曲', Chips('期間', [['month', '今月'], ['all', 'すべて']], 'month', list)), songs);
    draw('plays'); list('month');
  });
}

// ライブラリの点検（重複・リンク切れ）。報告だけで、何も自動では消さない。外すのは、選んで「リストから外す」（最近削除へ保管される）。
function AuditSettings() {
  const page = SettingsPage('重複とリンク切れ', Element('p', 'set-note', '調べています…')), epoch = modalEpoch;
  const paint = async () => {
    const report = await api.audit(); if (epoch !== modalEpoch || !$('modal').open) return;
    page.replaceChildren();
    const remove = (playlistId, entryId) => { const button = RowButton('リストから外す', async () => { button.disabled = true; try { await Action({ type: 'remove', playlistId, entryId }); await paint(); } finally { button.disabled = false; } }); return button; };
    const row = (title, detail, button) => { const line = Element('div', 'set-row'), text = Element('div', 'trash-text'); text.append(Element('strong', '', title), Element('span', 'auto-note', detail)); line.append(text, button); return line; };
    const same = report.duplicates.flatMap(item => item.entries.map((entry, index) => row(entry.title || '（無題）', `${item.playlistName}の${index + 1}つ目`, remove(item.playlistId, entry.id))));
    if (same.length) page.append(SettingsGroup('同じリストに2回以上ある曲', ...same));
    if (report.missing.length) page.append(SettingsGroup('ファイルが見つからない曲', ...report.missing.map(item => row(item.title, `${item.playlistName}（${item.fileName}）`, remove(item.playlistId, item.entryId)))));
    if (!same.length && !report.missing.length) page.append(Element('p', 'set-note', `${report.checked}曲を調べました。問題はありません。`));
  };
  Run(paint);
}

