'use strict';
const api = window.favecusBrowse, $ = id => document.getElementById(id);
let state = null, pending = false;
const Run = async action => { try { return await action(); } catch (error) { $('browse-message').textContent = error.message; } };
function Render(value) {
  state = value; $('browse-title').textContent = value.title; $('browse-title').title = value.url;
  $('browse-add').disabled = !value.canAdd || pending; $('browse-add').textContent = value.busy ? '動画を確認しています…' : 'この動画をプレイリストに追加';
  $('browse-back').disabled = !value.canBack; $('browse-forward').disabled = !value.canForward;
  $('browse-maximize').textContent = value.maximized ? '❐' : '□'; $('browse-maximize').setAttribute('aria-label', value.maximized ? '元のサイズに戻す' : '最大化');
  $('browse-sound').textContent = `試聴音声 ${value.muted ? 'オフ' : 'オン'}`; $('browse-sound').setAttribute('aria-pressed', String(!value.muted));
  $('browse-message').textContent = value.message || (!value.loggedIn ? '「設定」からBilibiliにログインしてください。' : value.video ? value.video.part > 1 ? `パート${value.video.part}を追加できます。` : '' : '動画を開くと、右上のボタンから追加できます。');
}
for (const command of ['back', 'forward', 'home', 'reload', 'minimize', 'maximize', 'close', 'sound']) $(`browse-${command}`).onclick = () => Run(() => api.command(command));
$('browse-search').addEventListener('submit', event => { event.preventDefault(); Run(() => api.command('search', $('browse-keyword').value)); });
$('browse-add').onclick = () => Run(async () => { if (pending) return; pending = true; if (state) Render(state); try { await api.add(); } finally { pending = false; if (state) Render(state); } });
api.onState(Render); Run(async () => Render(await api.state()));
