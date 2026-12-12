const agents = Array.from(document.querySelectorAll('.agents button'));
const stage = $('.stage');
const wires = $('.wires');
// Draw each path in the starting coordinate system, before the scroll transforms.
function connect() {
  const row = $('.agents');
  const styles = getComputedStyle(stage);
  const y = stage.offsetHeight * Number(styles.getPropertyValue('--start'));
  const end = y + Number(styles.getPropertyValue('--scale')) * ($('.peek').offsetTop + $('.peek').offsetHeight * .105);
  const height = Math.max(1, end - row.offsetTop - row.offsetHeight - $('.connect-copy').offsetTop);
  const width = row.offsetWidth;
  wires.style.height = height + 'px';
  wires.replaceChildren(...agents.map(button => {
    const line = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    const x = button.offsetLeft + button.offsetWidth / 2;
    line.setAttribute('d', 'M' + x + ' 2 C' + x + ' ' + height*.78 + ' ' + width*.5 + ' ' + height*.22 + ' ' + width*.5 + ' ' + height);
    line.classList.toggle('live', button.getAttribute('aria-pressed') === 'true');
    return line;
  }));
}
agents.forEach(agent => {
  agent.onclick = () => {
    agents.forEach(button => button.setAttribute('aria-pressed', agent === button));
    $('#agent').textContent = agent.textContent.trim();
    connect();
  };
});

// The demo is confined to the illustrated screen. It never connects to a local MCP server.
const mouse = $('.mouse');
let timers = [];
function resetDemo() {
  timers.forEach(clearTimeout);
  timers = [];
  $('.notes').classList.remove('open');
  mouse.classList.remove('tap');
  $('#app').textContent = 'Finder';
  $('#subject').textContent = '';
  $('#items').textContent = '';
  mouse.style.cssText = '';
}
function play() {
  resetDemo();
  const later = (ms, fn) => timers.push(setTimeout(fn, motionOff ? 0 : ms));
  const move = (x, y) => { mouse.style.left = x + '%'; mouse.style.top = y + '%'; };
  later(120, () => move(56, 92));
  later(1020, () => mouse.classList.add('tap'));
  later(1230, () => {
    $('.notes').classList.add('open');
    $('#app').textContent = 'Notes';
    mouse.classList.remove('tap');
    move(38, 28);
  });
  later(2140, () => mouse.classList.add('tap'));
  later(2380, () => move(76, 62));
  function type(selector, text, start) {
    if (motionOff) { $(selector).textContent = text; return; }
    Array.from(text).forEach((char, index) => later(start + index * 43, () => $(selector).textContent += char));
  }
  type('#subject', 'Weekend packing list', 2370);
  type('#items', '○  Sunglasses\n○  Walking shoes\n○  Phone charger\n○  Toothbrush', 3350);
}
$('.replay').onclick = () => {
  if (motionOff) chooseMotion(true);
  play();
};
let playing = false;
function update() {
  const scroll = window.scrollY;
  const hero = $('.hero');
  const intro = clamp(scroll / hero.offsetHeight);
  hero.style.setProperty('--intro-progress', intro);
  hero.style.setProperty('--intro-opacity', clamp(1.4 - intro * 2.4));
  const travel = $('#connect').offsetHeight - stage.offsetHeight;
  const fraction = clamp((scroll - hero.offsetHeight) / travel);
  const t = motionOff ? Number(fraction > .5) : clamp((fraction - .04) / .78);
  const progress = t * t * (3 - 2 * t);
  stage.style.setProperty('--progress', progress);
  stage.style.setProperty('--opening', clamp(1 - progress * 2.6));
  stage.style.setProperty('--caption', clamp((progress - .29) * 4));
  stage.style.setProperty('--end', clamp((progress - .54) * 2.7));
  $('.connect-copy').inert = $('.watch').inert = progress > .38;
  $('.demo-copy').inert = progress < .31;
  $('.finish').inert = progress < .6;
  if (progress >= .95 && !playing) {
    playing = true;
    play();
  } else if (progress < .62 && playing) {
    playing = false;
    resetDemo();
  }
}
function syncMotion() {
  $('.replay').lastChild.textContent = motionOff ? 'Play demo' : 'Replay';
  if (playing && motionOff) play();
  update();
}
window.addEventListener('motionchange', syncMotion);
syncMotion();
function resize() { connect(); update(); }
window.addEventListener('resize', resize);
window.addEventListener('scroll', update, {passive: true});
document.fonts.ready.then(resize);
resize();
