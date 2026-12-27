// Builds the website's stylesheet, names the site's own scripts after their
// content, and copies the vendored scripts out of the packages pinned in
// package-lock.json.
//
// The pages used to compile Tailwind in the browser from cdn.tailwindcss.com
// and load GSAP from cdn.jsdelivr.net: third-party code with no integrity
// check, run on every visit. The stylesheet is now compiled here, ahead of
// time, with the same Tailwind version, configuration and autoprefixer step
// the in-browser compiler ran, and GSAP is served from public/vendor/.
//
// The stylesheet is written as public/css/site.<first 16 hex of sha256>.css and
// every page in webapp/ is pointed at it: nginx serves css with a 30-day
// "immutable" cache, so a changed stylesheet must change its URL or returning
// visitors keep the old one. The scripts in public/js/ are written by hand and
// carry their hash for the same reason: edit one in place, then run this
// script, which renames it and updates the pages. The vendored files sit in a
// directory named after their version. The pages reference them all from the
// site root, because nginx answers any unknown path, such as /docs/ or an old
// link, with index.html, and a relative reference would then resolve under
// that path and 404.
//
// GSAP's licence is not open source and grants use on websites, not
// redistribution, so its files are ignored by git: this script copies them
// for local use, and fetch-vendored.sh downloads them for a deploy. Both
// produce the bytes whose sha256 third-party-assets.tsv records.
//
// Usage:  cd webapp/deploy && npm ci && node build-assets.mjs
// Then run test-third-party-assets.sh --rebuild and commit the result.
import { createHash } from 'node:crypto';
import { copyFile, mkdir, readdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import autoprefixer from 'autoprefixer';
import postcss from 'postcss';
import tailwindcss from 'tailwindcss';

const deployDir = path.dirname(fileURLToPath(import.meta.url));
const webappDir = path.dirname(deployDir);
// Every page, as Tailwind's content setting reads them, so a new page gets
// its classes compiled and is pointed at the stylesheet.
const pages = (await readdir(webappDir)).filter((name) => name.endsWith('.html')).sort();
const manifestPath = path.join(deployDir, 'third-party-assets.tsv');

const sha256 = (bytes) => createHash('sha256').update(bytes).digest('hex');

const lock = JSON.parse(await readFile(path.join(deployDir, 'package-lock.json'), 'utf8'));
function lockedPackage(name) {
  const entry = lock.packages[`node_modules/${name}`];
  if (!entry?.version || !entry.resolved?.startsWith('https://registry.npmjs.org/') || !entry.integrity) {
    throw new Error(`${name} is not pinned to the npm registry in package-lock.json`);
  }
  return { name, ...entry, dir: path.join(deployDir, 'node_modules', name) };
}

// Each package's files, the directory they are served from, and the licence
// they are distributed under.
const gsap = lockedPackage('gsap');
const tailwind = lockedPackage('tailwindcss');
const vendored = [
  {
    pkg: gsap,
    component: 'GSAP',
    // GSAP 3.12.5 ships no licence file; the notice at the top of each
    // minified file names the terms and must stay unaltered. Its header and
    // README name GreenSock's Standard "No Charge" License as published for
    // it; the 2025 licence at the same URL keeps earlier versions under the
    // terms they were released with.
    licence: 'GreenSock Standard "No Charge" License for GSAP 3.12.5 https://gsap.com/standard-license (not open source; not redistributed in this repository)',
    files: ['dist/gsap.min.js', 'dist/ScrollTrigger.min.js'],
  },
  {
    pkg: tailwind,
    component: 'Tailwind CSS',
    licence: 'MIT',
    // The compiled stylesheet contains Tailwind's preflight and utilities.
    files: ['LICENSE'],
  },
];

// Replaces every match of pattern in the page. expected is the number of
// matches the page must have, or null for any number.
async function replaceInPage(page, pattern, replacement, expected) {
  const file = path.join(webappDir, page);
  const html = await readFile(file, 'utf8');
  const found = html.match(new RegExp(pattern.source, 'g'))?.length ?? 0;
  if (expected !== null && found !== expected) {
    throw new Error(`${page}: expected ${expected} reference(s) matching ${pattern}, found ${found}`);
  }
  await writeFile(file, html.replace(new RegExp(pattern.source, 'g'), replacement));
}

// ── Vendored files ──────────────────────────────────────────────────────────
const rows = [];
for (const { pkg, component, licence, files } of vendored) {
  const outDir = path.join(webappDir, 'public', 'vendor', pkg.name);
  await rm(outDir, { recursive: true, force: true });
  await mkdir(path.join(outDir, pkg.version), { recursive: true });
  for (const file of files) {
    const out = path.join(outDir, pkg.version, path.basename(file));
    await copyFile(path.join(pkg.dir, file), out);
    rows.push([
      path.relative(webappDir, out).split(path.sep).join('/'),
      sha256(await readFile(out)),
      component,
      pkg.version,
      licence,
      `${pkg.resolved} (package/${file})`,
      `npm integrity ${pkg.integrity} in package-lock.json`,
    ].join('\t'));
  }
}
for (const page of pages) {
  await replaceInPage(page, /"\/public\/vendor\/gsap\/[^/"]+\//, `"/public/vendor/gsap/${gsap.version}/`, null);
}

// ── Site scripts ────────────────────────────────────────────────────────────
const jsDir = path.join(webappDir, 'public', 'js');
for (const old of await readdir(jsDir)) {
  const [, base] = old.match(/^([a-z]+)\.[0-9a-f]{16}\.js$/) ?? [];
  if (!base) continue; // test-third-party-assets.sh reports a script named otherwise
  const renamed = `${base}.${sha256(await readFile(path.join(jsDir, old))).slice(0, 16)}.js`;
  await rename(path.join(jsDir, old), path.join(jsDir, renamed));
  for (const page of pages) {
    await replaceInPage(page, new RegExp(`"/public/js/${base}\\.[0-9a-f]{16}\\.js"`), `"/public/js/${renamed}"`, null);
  }
}

// ── Stylesheet ──────────────────────────────────────────────────────────────
// Browserslist's "defaults" no longer includes Safari 17 and older, which still
// need -webkit-backdrop-filter for the blurred headers; the in-browser compiler
// emitted it. Safari 15 and later keep every prefix it emitted except the
// -webkit-text-decoration-* ones, which only Safari 12 and older need (checked
// with autoprefixer 10.7.1 against its output for each page).
const browsers = ['defaults', 'safari >= 15', 'ios_saf >= 15'];
const input = path.join(deployDir, 'site.css');
const css = (await readFile(path.join(deployDir, 'fonts.css'), 'utf8')) + '\n' + (await readFile(input, 'utf8'));
const cssDir = path.join(webappDir, 'public', 'css');
const result = await postcss([
  tailwindcss(path.join(deployDir, 'tailwind.config.js')),
  autoprefixer({ overrideBrowserslist: browsers }),
]).process(css, { from: input, to: path.join(cssDir, 'site.css') });
for (const warning of result.warnings()) console.warn(warning.toString());

const name = `site.${sha256(result.css).slice(0, 16)}.css`;
await mkdir(cssDir, { recursive: true });
for (const old of await readdir(cssDir)) {
  if (/^site\.[0-9a-f]{16}\.css$/.test(old)) await rm(path.join(cssDir, old));
}
await writeFile(path.join(cssDir, name), result.css);
for (const page of pages) {
  await replaceInPage(page, /"\/public\/css\/site\.[0-9a-f]{16}\.css"/, `"/public/css/${name}"`, 1);
}

// ── Manifest ────────────────────────────────────────────────────────────────
// Rows under public/vendor/ belong to this script; build-fonts.py owns the
// rows under public/fonts/ and writes the same header.
const header = [
  '# Every third-party file the website serves, with where it came from.',
  "# test-third-party-assets.sh fails when a file's sha256 differs from this",
  '# record, or when a file under public/vendor/ or public/fonts/ is missing',
  '# from it. Rows are written by build-assets.mjs and build-fonts.py.',
  '# path\tsha256\tcomponent\tversion\tlicence\tsource\tverified',
];
let kept = [];
try {
  kept = (await readFile(manifestPath, 'utf8'))
    .split('\n')
    .filter((line) => line && !line.startsWith('#') && !line.startsWith('public/vendor/'));
} catch (error) {
  if (error.code !== 'ENOENT') throw error;
}
const sorted = [...kept, ...rows].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
await writeFile(manifestPath, [...header, ...sorted].join('\n') + '\n');

console.log(`public/css/${name} (${Buffer.byteLength(result.css)} bytes)`);
