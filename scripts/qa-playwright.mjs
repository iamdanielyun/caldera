#!/usr/bin/env node
/**
 * Automated browser QA for the Caldera client.
 *
 * Boots the page in headless Chromium, waits for the WebGL2 context to come
 * up, then exercises the parts a human reviewer would: place every kind of
 * structure, run an eruption, cycle every shader inspector mode, and verify
 * a replay. Fails on any console error, any GLSL compile or link diagnostic,
 * any page exception, and any failed network request.
 *
 * Also records average frame time and writes the desktop and mobile
 * screenshots the README embeds.
 *
 *   node scripts/qa-playwright.mjs [--url http://host:port] [--keep]
 */

import { chromium } from 'playwright';
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { existsSync, mkdirSync } from 'node:fs';
import { extname, join, normalize, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(fileURLToPath(new URL('..', import.meta.url)));
const OUT = join(ROOT, 'qa-output');
const DESKTOP = { width: 1440, height: 900 };
const MOBILE = { width: 390, height: 844 };

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
};

/** Static server rooted at the repo, path-traversal guarded. */
function serve() {
  return new Promise((ok) => {
    const srv = createServer(async (req, res) => {
      const rel = normalize(decodeURIComponent(req.url.split('?')[0]))
        .replace(/^(\.\.[/\\])+/, '');
      let file = join(ROOT, rel === '/' ? 'index.html' : rel);
      if (!file.startsWith(ROOT)) { res.writeHead(403).end(); return; }
      try {
        const body = await readFile(file);
        res.writeHead(200, { 'content-type': MIME[extname(file)] || 'application/octet-stream' });
        res.end(body);
      } catch {
        res.writeHead(404).end('not found');
      }
    });
    srv.listen(0, '127.0.0.1', () => ok({ srv, port: srv.address().port }));
  });
}

const problems = [];
const notes = [];

function attach(page, label) {
  page.on('console', (m) => {
    const text = m.text();
    const type = m.type();
    if (type === 'error') problems.push(`[${label}] console.error: ${text}`);
    // Shader diagnostics surface as warnings, not errors; both are failures
    // here, because a GLSL warning today is a driver-specific break tomorrow.
    // Driver *performance* notices are excluded: the "GPU stall due to
    // ReadPixels" line is this harness's own pixel probe talking back.
    else if (type === 'warning'
             && /shader|glsl|program|uniform|attribute|GLSL/i.test(text)
             && !/GL Driver Message .*Performance/i.test(text)) {
      problems.push(`[${label}] gl warning: ${text}`);
    }
  });
  page.on('pageerror', (e) => problems.push(`[${label}] pageerror: ${e.message}`));
  page.on('requestfailed', (r) => {
    problems.push(`[${label}] request failed: ${r.url()} — ${r.failure()?.errorText}`);
  });
}

async function waitForEngine(page) {
  await page.waitForFunction(() => {
    const fatal = document.getElementById('fatal');
    if (fatal && fatal.classList.contains('show')) {
      throw new Error('engine reported fatal: ' + document.getElementById('fatalMsg').textContent);
    }
    return window.__caldera && window.__caldera.ready();
  }, null, { timeout: 30000 });
}

async function main() {
  const argv = process.argv.slice(2);
  const urlArg = argv.includes('--url') ? argv[argv.indexOf('--url') + 1] : null;
  if (!existsSync(OUT)) mkdirSync(OUT, { recursive: true });

  let server = null;
  let base = urlArg;
  if (!base) {
    server = await serve();
    base = `http://127.0.0.1:${server.port}/`;
  }
  console.log(`QA target: ${base}`);

  const browser = await chromium.launch({
    args: ['--use-gl=swiftshader', '--enable-unsafe-swiftshader', '--no-sandbox'],
  });

  try {
    /* ---------------------------------------------------------- desktop */
    const ctx = await browser.newContext({ viewport: DESKTOP, deviceScaleFactor: 2 });
    const page = await ctx.newPage();
    attach(page, 'desktop');
    await page.goto(base, { waitUntil: 'domcontentloaded' });
    await waitForEngine(page);
    notes.push('engine initialised');

    const renderer = await page.evaluate(() => {
      const c = document.createElement('canvas');
      const g = c.getContext('webgl2');
      const d = g.getExtension('WEBGL_debug_renderer_info');
      return d ? g.getParameter(d.UNMASKED_RENDERER_WEBGL) : 'unknown';
    });
    notes.push(`renderer: ${renderer}`);

    // Let the opening frames and the erosion bake settle.
    await page.waitForTimeout(1500);

    /* --- place one of every structure --- */
    await page.evaluate(() => {
      const C = window.__caldera;
      // Tiles near the crater floor, where the lava actually goes.
      C.place(400, 0);  // raise dike
      C.place(401, 0);
      C.place(432, 1);  // carve channel
      C.place(433, 2);  // thermal condenser
      C.place(465, 3);  // basalt conduit
      C.place(466, 4);  // detonate vent plug
    });
    let st = await page.evaluate(() => window.__caldera.state());
    if (st.actions.length !== 6) problems.push(`expected 6 actions logged, got ${st.actions.length}`);
    notes.push(`actions logged: ${st.actions.length}`);

    /* --- run a full eruption wave --- */
    // Generous: this runs on a software rasteriser in CI, where a 2880x1800
    // six-pass frame costs ~200 ms. The dt clamp that prevents the spiral of
    // death also makes playback run in slow motion at that frame rate.
    await page.evaluate(() => window.__caldera.erupt());
    await page.waitForFunction(() => window.__caldera.state().phase === 'build',
      null, { timeout: 90000 });
    st = await page.evaluate(() => window.__caldera.state());
    if (st.waves !== 1) problems.push(`expected wave 1 after erupt, got ${st.waves}`);
    if (!st.hash) problems.push('no state hash after a settled wave');
    if (!(st.score > 0)) problems.push(`expected a positive score, got ${st.score}`);
    notes.push(`wave 1: score ${st.score}, spires ${st.spires}, hash ${st.hash?.slice(0, 18)}…`);
    notes.push(`draw calls ${st.draws}, instances ${st.instances}`);

    /* --- every shader inspector mode must render without a diagnostic --- */
    const MODES = ['Beauty', 'Normals', 'Flow', 'Sediment', 'Shadow', 'Wireframe'];
    for (let i = 0; i < MODES.length; i++) {
      await page.evaluate((m) => window.__caldera.setDebug(m), i);
      await page.waitForTimeout(260);
      const blank = await page.evaluate(() => {
        const c = document.getElementById('gl');
        const g = c.getContext('webgl2');
        const px = new Uint8Array(4 * 64);
        g.readPixels(Math.floor(c.width / 2) - 8, Math.floor(c.height / 2) - 4,
                     8, 8, g.RGBA, g.UNSIGNED_BYTE, px);
        return px.every((v, idx) => idx % 4 === 3 || v === 0);
      });
      if (blank) problems.push(`inspector mode ${MODES[i]} rendered an all-black centre`);
      if (i === 1 || i === 5) {
        await page.screenshot({ path: join(OUT, `inspector-${MODES[i].toLowerCase()}.png`) });
      }
    }
    await page.evaluate(() => window.__caldera.setDebug(0));
    notes.push(`inspector: ${MODES.length} modes rendered`);

    /* --- replay verification --- */
    await page.evaluate(() => window.__caldera.verifyReplay());
    await page.waitForTimeout(300);
    const verified = await page.evaluate(() =>
      [...document.querySelectorAll('#log div')].some((d) => /replay verified/.test(d.textContent)));
    if (!verified) problems.push('replay verification did not report a match');
    else notes.push('replay verified in-page');

    /* --- frame time over a sustained window --- */
    await page.waitForTimeout(500);
    const perf = await page.evaluate(async () => {
      const samples = [], cpu = [];
      for (let i = 0; i < 90; i++) {
        await new Promise((r) => requestAnimationFrame(r));
        samples.push(window.__caldera.frameMs());
        cpu.push(window.__caldera.cpuMs());
      }
      samples.sort((a, b) => a - b);
      cpu.sort((a, b) => a - b);
      return {
        fps: window.__caldera.fps(),
        median: samples[Math.floor(samples.length / 2)],
        p95: samples[Math.floor(samples.length * 0.95)],
        cpu: cpu[Math.floor(cpu.length / 2)],
      };
    });
    notes.push(`wall-clock frame: median ${perf.median.toFixed(1)}ms, p95 ${perf.p95.toFixed(1)}ms, ` +
               `${perf.fps.toFixed(0)} fps`);
    notes.push(`cpu per frame: ${perf.cpu.toFixed(2)}ms (JS only; GPU runs async)`);

    await page.waitForTimeout(400);
    await page.screenshot({ path: join(OUT, 'desktop.png') });
    notes.push('captured qa-output/desktop.png (1440x900 @2x)');
    await ctx.close();

    /* ----------------------------------------------------------- mobile */
    const mctx = await browser.newContext({
      viewport: MOBILE, deviceScaleFactor: 3, isMobile: true, hasTouch: true,
    });
    const mpage = await mctx.newPage();
    attach(mpage, 'mobile');
    await mpage.goto(base, { waitUntil: 'domcontentloaded' });
    await waitForEngine(mpage);
    await mpage.waitForTimeout(1600);
    await mpage.evaluate(() => { window.__caldera.place(400, 0); window.__caldera.erupt(); });
    await mpage.waitForFunction(() => window.__caldera.state().phase === 'build',
      null, { timeout: 90000 });
    await mpage.waitForTimeout(400);
    await mpage.screenshot({ path: join(OUT, 'mobile.png') });
    notes.push('captured qa-output/mobile.png (390x844 @3x)');
    await mctx.close();
  } finally {
    await browser.close();
    if (server) server.srv.close();
  }

  console.log('\n--- notes ---');
  for (const n of notes) console.log('  ' + n);

  if (problems.length) {
    console.error(`\n--- ${problems.length} problem(s) ---`);
    for (const p of problems) console.error('  ' + p);
    process.exit(1);
  }
  console.log('\nQA passed: no console errors, no shader diagnostics, no failed requests.');
}

main().catch((e) => { console.error('QA harness failed:', e); process.exit(1); });
