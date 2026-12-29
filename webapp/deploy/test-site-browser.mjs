// Opens every page of the website in headless Chrome, uses its controls, and
// fails on anything the browser reports: a message about the content security
// policy, any console warning or error, an uncaught exception, a failed
// request, or a request to another host. test-site-headers.sh starts the server
// and runs this. It speaks the DevTools protocol through Node's own WebSocket,
// so it needs no package.
//
// Usage:  node test-site-browser.mjs <host name> <port on 127.0.0.1>
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const [host, port] = process.argv.slice(2);
const browser = [
  process.env.CHROME,
  '/usr/bin/google-chrome',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
].find((file) => file && existsSync(file));
if (!host || !port || !browser) {
  console.error(browser ? 'usage: test-site-browser.mjs <host> <port>' : 'Chrome not found; set CHROME');
  process.exit(2);
}

// ── DevTools connection ─────────────────────────────────────────────────────
const profile = await mkdtemp(path.join(tmpdir(), 'site-browser-'));
const chrome = spawn(browser, [
  '--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`, '--no-first-run',
  '--disable-background-networking', '--disable-component-update', '--ignore-certificate-errors',
  // The site's real name, so 'self' in the policy means what it means live.
  `--host-resolver-rules=MAP ${host}:443 127.0.0.1:${port}, MAP * ~NOTFOUND`,
  'about:blank',
], { stdio: ['ignore', 'ignore', 'pipe'] });
let said = '';
chrome.stderr.on('data', (text) => { said = (said + text).slice(-2000); });
const exited = new Promise((resolve) => chrome.once('exit', resolve));

let failures = 0;
function report(name, problems) {
  if (problems.length === 0) { console.log(`  ok   ${name}`); return; }
  failures += 1;
  console.log(`  FAIL ${name}`);
  for (const problem of problems) console.log(`       ${problem}`);
}

async function connect() {
  // A busy runner can take much longer than a desk to start it.
  for (let i = 0; i < 600 && chrome.exitCode === null && chrome.signalCode === null; i += 1) {
    const text = await readFile(path.join(profile, 'DevToolsActivePort'), 'utf8').catch(() => '');
    const [debugPort, endpoint] = text.split('\n');
    if (endpoint) {
      const socket = new WebSocket(`ws://127.0.0.1:${debugPort}${endpoint}`);
      await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
      return socket;
    }
    await sleep(100);
  }
  throw new Error(`Chrome did not start (exit ${chrome.exitCode ?? chrome.signalCode ?? 'none'}): ${said}`);
}

let socket;
let nextId = 0;
const waiting = new Map();
const listeners = new Set();
function send(method, params = {}, sessionId = undefined) {
  nextId += 1;
  const id = nextId;
  socket.send(JSON.stringify({ id, method, params, sessionId }));
  return new Promise((resolve, reject) => waiting.set(id, { resolve, reject, method }));
}

// One page in a tab of its own, with everything the browser says about it.
async function openPage(url, width) {
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
  const call = (method, params) => send(method, params, sessionId);
  const messages = [];
  // By the document that was loaded: the empty page of a new tab reports its
  // own end too, and on a slow machine only after the tab was attached to.
  const loaded = new Set();
  const listener = (event) => {
    if (event.sessionId !== sessionId) return;
    const p = event.params;
    if (event.method === 'Page.lifecycleEvent' && p.name === 'load') loaded.add(p.loaderId);
    if (event.method === 'Log.entryAdded' && p.entry.level !== 'verbose') messages.push(`${p.entry.source}: ${p.entry.text}`);
    if (event.method === 'Runtime.consoleAPICalled' && ['error', 'warning', 'assert'].includes(p.type)) {
      messages.push(`console.${p.type}: ${p.args.map((a) => a.value ?? a.description).join(' ')}`);
    }
    if (event.method === 'Runtime.exceptionThrown') {
      messages.push(`exception: ${p.exceptionDetails.exception?.description ?? p.exceptionDetails.text}`);
    }
    if (event.method === 'Audits.issueAdded' && p.issue.code === 'ContentSecurityPolicyIssue') {
      const d = p.issue.details.contentSecurityPolicyIssueDetails;
      messages.push(`policy: ${d.violatedDirective} ${d.blockedURL ?? d.contentSecurityPolicyViolationType}`);
    }
    if (event.method === 'Network.requestWillBeSent' && /^(https?|wss?):/.test(p.request.url)
        && new URL(p.request.url).host !== host) messages.push(`request to another host: ${p.request.url}`);
    if (event.method === 'Network.responseReceived' && p.response.status >= 400) messages.push(`${p.response.status}: ${p.response.url}`);
    if (event.method === 'Network.loadingFailed' && !p.canceled) messages.push(`failed request: ${p.errorText} ${p.blockedReason ?? ''}`);
  };
  listeners.add(listener);
  for (const domain of ['Page', 'Runtime', 'Log', 'Network', 'Audits']) await call(`${domain}.enable`);
  await call('Emulation.setDeviceMetricsOverride', { width, height: 900, deviceScaleFactor: 1, mobile: width < 600 });
  await call('Page.setLifecycleEventsEnabled', { enabled: true });
  const { loaderId, errorText } = await call('Page.navigate', { url });
  for (let i = 0; !loaded.has(loaderId); i += 1) {
    if (errorText || i === 600) throw new Error(`${url} did not load${errorText ? `: ${errorText}` : ''}`);
    await sleep(100);
  }
  const evaluate = async (expression) => {
    const { result, exceptionDetails } = await call('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true, userGesture: true });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  };
  const press = async (key, code, modifiers = 0) => {
    const params = { key, code, modifiers, windowsVirtualKeyCode: key.length === 1 ? key.toUpperCase().charCodeAt(0) : undefined };
    await call('Input.dispatchKeyEvent', { type: 'rawKeyDown', ...params });
    await call('Input.dispatchKeyEvent', { type: 'keyUp', ...params });
  };
  const close = async () => { listeners.delete(listener); await send('Target.closeTarget', { targetId }); };
  return { evaluate, press, messages, close };
}

// ── What each page must do ──────────────────────────────────────────────────
const CONTROL = 4; // the DevTools bit for the Command key
const visible = (selector) => `(() => { const e = document.querySelector(${JSON.stringify(selector)}); return !!e && e.checkVisibility(); })()`;
const click = (selector) => `document.querySelector(${JSON.stringify(selector)}).click()`;
const dark = `document.documentElement.classList.contains('dark')`;

async function theme(page, expect) {
  const before = await page.evaluate(dark);
  await page.evaluate(click('#themeToggleBtn'));
  expect('the theme button changes the theme', await page.evaluate(dark) === !before);
  expect('the theme is remembered', await page.evaluate(`localStorage.getItem('berry_theme')`) === (before ? 'light' : 'dark'));
}

async function home(page, expect) {
  await theme(page, expect);
  // Every control once, including the ones the script creates.
  const count = await page.evaluate(`(async () => {
    const buttons = [...document.querySelectorAll('[data-click]')];
    for (const b of buttons) { b.click(); await new Promise((r) => setTimeout(r, 15)); }
    return buttons.length;
  })()`);
  expect(`all controls were used (${count})`, count > 60);
  await page.press('Escape', 'Escape');
  expect('Escape closes the picture', !await page.evaluate(visible('#lightboxModal')));

  // Each tab against the others, so a new screenshot needs no change here.
  const shots = await page.evaluate(`[...document.querySelectorAll('.hero-tab')].map((tab) => {
    tab.click();
    return document.getElementById('heroShotImg').src;
  })`);
  expect('each workspace tab has its own picture', shots.length > 1 && new Set(shots).size === shots.length);
  await page.evaluate(click('.tour-tab[data-arg="0"]'));
  await page.evaluate(click('#tItem-2'));
  expect('a tour item marks its pin', await page.evaluate(`document.getElementById('tPin-2').classList.contains('is-active')`));
  await page.evaluate(click('.gal-cat[data-arg="conn"]'));
  expect('the gallery filter leaves two pictures', await page.evaluate(`document.querySelectorAll('#galleryGrid > div').length`) === 2);
  await page.evaluate(click('#galleryGrid img'));
  expect('a gallery picture opens', await page.evaluate(visible('#lightboxModal')));
  const first = await page.evaluate(`document.getElementById('lightboxImg').src`);
  await page.press('ArrowRight', 'ArrowRight');
  expect('the arrow key shows the next picture', await page.evaluate(`document.getElementById('lightboxImg').src`) !== first);
  await page.evaluate(click('#lightboxImg'));
  expect('a click on the picture keeps it open', await page.evaluate(visible('#lightboxModal')));
  await page.evaluate(click('#lightboxModal'));
  expect('a click beside the picture closes it', !await page.evaluate(visible('#lightboxModal')));
  await page.evaluate(click('.eng-cat[data-arg="sql"]'));
  expect('the engine filter leaves five engines', await page.evaluate(`document.querySelectorAll('#enginesGrid > div').length`) === 5);
  await page.evaluate(click('.inst-tab[data-arg="dmg"]'));
  expect('the DMG tab shows only its panel', await page.evaluate(visible('#instPanel-dmg')) && !await page.evaluate(visible('#instPanel-brew')));
  expect('the DMG panel shows the checksum', /\b[0-9a-f]{64}\b/.test(await page.evaluate(`document.getElementById('instPanel-dmg').innerText`)));
  await page.evaluate(click('#shortcutsGrid button'));
  expect('a shortcut is explained', await page.evaluate(`document.getElementById('shortcutHud').textContent.includes('Execute Query')`));
  await page.press('k', 'KeyK', CONTROL);
  expect('Command-K opens the command palette', await page.evaluate(visible('#cmdModal')));
  await page.evaluate(click('#cmdModal [data-click="runCmdJump"]'));
  expect('a jump closes the command palette', !await page.evaluate(visible('#cmdModal')));
}

async function docs(page, expect, width) {
  await theme(page, expect);
  await page.evaluate(`document.querySelectorAll('[data-copy]').forEach((b) => b.click())`);
  const shown = `[...document.querySelectorAll('.doc-section')].filter((s) => s.style.display !== 'none').length`;
  const all = await page.evaluate(shown);
  if (width < 1024) {
    await page.evaluate(click('#mobileTocBtn'));
    expect('the contents drawer opens', await page.evaluate(visible('#mobileTocDrawer')));
  }
  await page.press('k', 'KeyK', CONTROL);
  const input = width < 1024 ? 'mobileDocSearch' : 'docSearch';
  expect('Command-K moves to the search field', await page.evaluate(`document.activeElement.id`) === input);
  const search = (text) => `(() => { const i = document.getElementById('${input}'); i.value = ${JSON.stringify(text)}; i.dispatchEvent(new Event('input')); })()`;
  await page.evaluate(search('Keychain'));
  const found = await page.evaluate(shown);
  expect(`the search narrows the sections (${found} of ${all})`, found > 0 && found < all);
  await page.evaluate(search(''));
  expect('an empty search shows every section again', await page.evaluate(shown) === all);
}

const PAGES = [['/', home], ['/docs', docs], ['/privacy', async () => {}]];

try {
  socket = await connect();
  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    if (message.id === undefined) { for (const listener of listeners) listener(message); return; }
    const { resolve, reject, method } = waiting.get(message.id);
    waiting.delete(message.id);
    if (message.error) reject(new Error(`${method}: ${message.error.message}`)); else resolve(message.result);
  };

  for (const [url, use] of PAGES) {
    for (const width of [1280, 390]) {
      const page = await openPage(`https://${host}${url}`, width);
      const wrong = [];
      await use(page, (what, holds) => { if (!holds) wrong.push(`does not hold: ${what}`); }, width);
      // To the end and back, so every lazy picture loads.
      await page.evaluate(`(async () => {
        for (let y = 0; y < document.body.scrollHeight; y += 600) { scrollTo(0, y); await new Promise((r) => setTimeout(r, 40)); }
      })()`);
      await sleep(500);
      const broken = await page.evaluate(`[...document.images].filter((i) => i.currentSrc && i.complete && !i.naturalWidth).map((i) => i.currentSrc)`);
      report(`${url} at ${width} points`, [...wrong, ...broken.map((src) => `picture not shown: ${src}`), ...page.messages]);
      await page.close();
    }
  }

  // The policy is in force and this test would see it break a page. The
  // server under test has no Cloudflare in front, which adds the script of the
  // visitor statistics, so a script element with such an address stands in.
  // No request leaves the machine: Chrome resolves only the site's name.
  for (const [name, script, allowed] of [
    ['an inline script is refused and reported', { textContent: 'window.inlineRan = true' }, false],
    ['the script of the visitor statistics is allowed', { src: 'https://static.cloudflareinsights.com/beacon.min.js/v1' }, true],
    ['a script from any other host is refused and reported', { src: 'https://cdn.example/a.js' }, false],
  ]) {
    const page = await openPage(`https://${host}/privacy`, 1280);
    await page.evaluate(`document.body.append(Object.assign(document.createElement('script'), ${JSON.stringify(script)}))`);
    await sleep(300);
    const ran = await page.evaluate('window.inlineRan === true');
    const refused = page.messages.some((m) => /content security policy/i.test(m));
    // An allowed script gets as far as the name lookup, which fails here.
    const requested = page.messages.some((m) => m.includes('ERR_NAME_NOT_RESOLVED'));
    report(name, !ran && refused === !allowed && requested === allowed ? [] : [`ran: ${ran}`, ...page.messages]);
    await page.close();
  }
} catch (error) {
  report('the browser run', [error.stack]);
} finally {
  chrome.kill();
  await exited;
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
}
process.exit(failures === 0 ? 0 : 1);
