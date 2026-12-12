const routes = {local: 'Localhost', network: 'LAN', cloud: 'Cloudflare'};
const descriptions = {
  guide: 'Welcome screen in Baymac’s setup guide',
  general: 'General settings for Accessibility, Screen Recording and scripting',
  connect: 'Agent setup in Connect settings with the token hidden',
  remote: 'Remote Access settings for quick and custom Cloudflare tunnels'
};

function bindPicker(selector, onSelect) {
  const buttons = document.querySelectorAll(selector + ' button');
  for (const button of buttons) {
    button.addEventListener('click', () => {
      buttons.forEach(item => item.setAttribute('aria-pressed', item === button));
      onSelect(button.dataset);
    });
  }
}

bindPicker('.paths', ({path}) => {
  $('#via').textContent = routes[path];
  for (const svg of document.querySelectorAll('[data-via]')) {
    svg.toggleAttribute('hidden', svg.dataset.via !== path);
  }
  for (const article of document.querySelectorAll('.route-details article')) {
    article.hidden = article.id !== path;
  }
});

bindPicker('.previews', ({window: name}) => {
  const image = $('.preview img');
  image.src = 'assets/' + name + '.webp';
  image.alt = descriptions[name];
});
