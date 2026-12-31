const $ = selector => document.querySelector(selector);
let motionOff = false;
const clamp = n => Math.max(0, Math.min(1, n));

const modal = $('dialog');
document.querySelectorAll('[data-releases]').forEach(link => {
  link.addEventListener('click', event => {
    if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    modal.showModal();
    refreshReleases();
  });
});
$('.close').onclick = () => modal.close();
modal.onclick = event => {
  if (event.target !== modal) return;
  const r = modal.getBoundingClientRect();
  if (event.clientX < r.left || event.clientX > r.right || event.clientY < r.top || event.clientY > r.bottom) modal.close();
};

// Keep the static latest-download links usable even when GitHub limits API requests.
async function github(path, render) {
  const key = 'baymac:repo' + path;
  try {
    const cached = JSON.parse(localStorage.getItem(key));
    if (cached) {
      render(cached.data);
      if (Date.now() - cached.time < 60000) return;
    }
  } catch { /* Storage may be unavailable. */ }
  try {
    const response = await fetch('https://api.github.com/repos/rabeeh-ta/baymac' + path);
    if (!response.ok) throw new Error("GitHub unavailable");
    const data = await response.json();
    render(data);
    try { localStorage.setItem(key, JSON.stringify({time: Date.now(), data})); } catch {}
  } catch {
    // Pages publishes a public snapshot with every release. No credentials in the browser.
    try {
      const response = await fetch(path ? 'releases.json' : 'stars.json');
      if (response.ok) render(await response.json());
    } catch { /* Keep the existing links available offline. */ }
  }
}
if ($('.stars')) github('', repo => {
  if (!Number.isInteger(repo.stargazers_count)) return;
  $('.stars span').textContent = new Intl.NumberFormat('en', {notation: 'compact'}).format(repo.stargazers_count);
  $('.stars').hidden = false;
});
function renderReleases(releases) {
  const builds = [];
  for (const release of releases) {
    const dmg = release.assets.find(asset => asset.name === 'Baymac.dmg');
    if (!dmg || release.prerelease || release.draft) continue;
    const name = release.tag_name.replace(/^build-(\d+)-.*$/, 'Build $1');
    const size = (dmg.size / 1000000).toFixed(2) + ' MB';
    const date = new Date(release.published_at).toLocaleDateString('en', {dateStyle: 'medium'});
    const row = document.createElement('li');
    const link = document.createElement('a');
    link.href = release.html_url;
    link.textContent = name + (builds.length ? '' : ' · Latest');
    const meta = document.createElement('small');
    meta.textContent = date + ' · ' + size;
    link.append(meta);
    const download = document.createElement('a');
    download.href = dmg.browser_download_url;
    download.textContent = 'DMG ↓';
    download.setAttribute('aria-label', 'Download ' + name + ' for Mac');
    const files = document.createElement('span');
    files.append(download);
    const apk = release.assets.find(asset => asset.name === 'Baymac.apk');
    if (apk) {
      const phone = document.createElement('a');
      phone.href = apk.browser_download_url;
      phone.textContent = 'APK ↓';
      phone.setAttribute('aria-label', 'Download ' + name + ' for Android');
      files.append('\u2003', phone);
    }
    row.append(link, files);
    if (!builds.length && $('#version')) $('#version').textContent = name + ' ↗';
    builds.push(row);
    if (builds.length === 4) break;
  }
  if (builds.length) $('#builds').replaceChildren(...builds);
}

function refreshReleases() {
  github('/releases?per_page=8', renderReleases);
}
refreshReleases();
document.addEventListener('visibilitychange', () => {
  if (!document.hidden) refreshReleases();
});

function setMotion(enabled) {
  motionOff = !enabled;
  document.documentElement.classList.toggle('reduced', motionOff);
  const toggle = $('.motion');
  toggle.setAttribute('aria-pressed', enabled);
  toggle.title = enabled ? 'Pause animations' : 'Play animations';
  toggle.querySelector('span').textContent = toggle.title;
  window.dispatchEvent(new Event('motionchange'));
}
function chooseMotion(enabled) {
  try { sessionStorage.setItem('baymac-motion', String(enabled)); } catch {}
  setMotion(enabled);
}
$('.motion').onclick = () => chooseMotion(motionOff);
try {
  const saved = sessionStorage.getItem('baymac-motion');
  if (saved !== null) motionOff = saved !== 'true';
} catch {}
setMotion(!motionOff);
function shadeHeader() {
  $('header').style.setProperty('--header', clamp(window.scrollY / 100));
}
window.addEventListener('scroll', shadeHeader, {passive: true});
shadeHeader();
