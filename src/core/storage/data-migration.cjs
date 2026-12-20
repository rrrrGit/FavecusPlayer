'use strict';
const fs = require('node:fs'), path = require('node:path');
function SafeLstat(target) {
  try { return fs.lstatSync(target); }
  catch (error) { if (error && error.code === 'ENOENT') return null; throw error; }
}
function RenameOwnedFolder(from, to) {
  const fromStat = SafeLstat(from);
  if (!fromStat) return;
  if (!fromStat.isDirectory() || fromStat.isSymbolicLink()) throw new Error('保存フォルダーを確認できません。');
  const toStat = SafeLstat(to);
  if (toStat) {
    if (toStat.isSymbolicLink() || !toStat.isDirectory() || fs.readdirSync(to).length) throw new Error('旧名と新名の保存フォルダーが両方あります。上書きを避けるため移行を中断しました。');
    fs.rmdirSync(to);
  }
  fs.renameSync(from, to);
}
function PrepareDataDirectory(appData) {
  const directory = path.join(appData, 'Favecus Player');
  RenameOwnedFolder(path.join(appData, 'Focus Player'), directory);
  const dirStat = SafeLstat(directory);
  if (dirStat && (dirStat.isSymbolicLink() || !dirStat.isDirectory())) throw new Error('リンク先の保存フォルダーは使用できません。');
  fs.mkdirSync(directory, { recursive: true });
  for (const service of ['bilibili', 'youtube']) RenameOwnedFolder(path.join(directory, 'Partitions', `focus-${service}`), path.join(directory, 'Partitions', `favecus-${service}`));
  return directory;
}
module.exports = { PrepareDataDirectory };
