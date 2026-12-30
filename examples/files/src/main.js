import { files } from 'vite-plugin-cross/client';

const directory = document.querySelector('#directory');
const filename = document.querySelector('#filename');
const content = document.querySelector('#content');
const status = document.querySelector('#status');
const entries = document.querySelector('#entries');
const fullPath = name => [directory.value.replace(/\/+$/, ''), name].filter(Boolean).join('/');
let dirty = false;
content.addEventListener('input', () => { dirty = true; });
const canLeave = () => !dirty || window.confirm('未保存の変更を破棄しますか？');
async function refresh() {
  try {
    const list = await files.list(directory.value);
    entries.replaceChildren();
    for (const entry of list.sort((a, b) => a.type.localeCompare(b.type) || a.name.localeCompare(b.name))) {
      if (entry.type === 'other') continue;
      const li = document.createElement('li');
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = `${entry.type === 'directory' ? '📁' : '📄'} ${entry.name}`;
      button.onclick = async () => {
        if (!canLeave()) return;
        try {
          if (entry.type === 'directory') { directory.value = fullPath(entry.name); dirty = false; filename.value = ''; content.value = ''; await refresh(); }
          else { const text = await files.read(fullPath(entry.name)); filename.value = entry.name; content.value = text; dirty = false; status.textContent = `${entry.name} を開きました`; }
        } catch (error) { status.textContent = error.message; }
      };
      li.append(button); entries.append(li);
    }
    status.textContent = `${list.length} 件 · HOME/${directory.value}`;
  } catch (error) { status.textContent = `接続できません: ${error.message}。Crossが起動していることを確認してください。`; }
}
document.querySelector('#navigate').onsubmit = event => { event.preventDefault(); if (canLeave()) { dirty = false; filename.value = ''; content.value = ''; void refresh(); } };
document.querySelector('#parent').onclick = () => { if (canLeave()) { directory.value = directory.value.split('/').filter(Boolean).slice(0, -1).join('/'); dirty = false; filename.value = ''; content.value = ''; void refresh(); } };
document.querySelector('#editor').onsubmit = async event => {
  event.preventDefault();
  if (!filename.value || /[/\\]/.test(filename.value)) { status.textContent = 'ファイル名には区切り文字を使えません'; return; }
  const button = document.querySelector('#save'); button.disabled = true;
  try { await files.write(fullPath(filename.value), content.value); dirty = false; await refresh(); status.textContent = `${filename.value} を保存しました`; }
  catch (error) { status.textContent = `保存できません: ${error.message}`; }
  finally { button.disabled = false; }
};
window.addEventListener('beforeunload', event => { if (dirty) event.preventDefault(); });
void refresh();
