// One visit of one site inside a Playwright batch run, the twin of
// parrot/common/batch-site.sh. tools/batch.py --driver playwright writes the
// batch files that call it.
//
// GMT's gmt-playwright-ipc.js holds one browser for the whole run and evals each
// "playwright" flow command inside its own scope, where `browser`, `context` and
// `page` are its variables. A batch command loads this module once and passes
// them in, for example
//
//   globalThis.B = globalThis.B || require("/tmp/repo/playwright/batch-site.js");
//   ({ context, page } = await B.begin(browser, context, { n: 68, variant: "reject",
//       url: "https://cursor.com/", clicks: "1207,850", clickAt: 6 }));
//
// The stages are the ones of the Parrot batches, with the same names:
//
//   begin   hidden    report the previous visit's RESULT note, close its
//                     context, warm the squid cache in a context of its own
//                     with the same clicks, open a fresh context for the visit
//   visit   MEASURED  navigate, the consent clicks; phase-clock.sh idles to 33 s
//   shot    hidden    review screenshot, and what the page shows as a STATE note
//   scroll  MEASURED  25 wheel ticks of 138 px; phase-clock.sh idles to 7 s
//   end     hidden    only after the last visit: close it and report its RESULT
//
// A FRESH CONTEXT IS THE FRESH PROFILE. Parrot starts a new Firefox from a copy
// of a profile for every visit. Playwright keeps one browser for the run, as
// GMT's website templates do, and gives every visit a new browser context: no
// cookies, no storage and no HTTP cache of an earlier visit.
//
// NOTHING HERE THROWS. A Playwright command that throws fails the whole GMT
// run, which in a batch throws away every visit after it. Every stage catches
// its errors and writes them into the visit's RESULT note instead, like
// batch-site.sh does. A visit that failed still gets its two measured phases,
// idling to the same deadlines, so that the timing of every later visit stays
// the same.
//
// NOTES. GMT stores a note from a console command's stdout when the command
// sets read-notes-stdout. The eval'd JavaScript has no such stdout, so the
// notes go to NOTES_FILE and the console command after each stage prints and
// empties it (playwright/flush-notes.sh). The format is batch-site.sh's:
//
//   <16-digit µs timestamp> batch-site <n>-<variant> RESULT ok <url>
//   <16-digit µs timestamp> batch-site <n>-<variant> RESULT failed:<stage> <url> <reason>
//   <16-digit µs timestamp> batch-site <n>-<variant> STATE <json>
//
// THE GEOMETRY. banner-scan/find-clicks.py found the clicks in Parrot's
// Firefox 155: a 1440x900 window at 0,0 whose page starts at 0,85 and is
// 1440x815 (mozInnerScreenX/Y, innerWidth/Height). A headless browser has no
// toolbar, so the viewport here is set to the same 1440x815 and a click at
// screen x,y goes to page x,y-85. The scroll pointer sits where Parrot's
// scroll.parrot puts it, 720,500 on the screen.
//
// THE WHEEL. One X wheel tick (button 5) scrolled Parrot's Firefox 155 by
// 138 px on wikipedia.org, github.com, bbc.com and pypi.org, measured on
// 2026-12-08 in ribalba/parrot-browsers:v1. Firefox scrolls a tick by lines,
// so the distance depends on the page's font, and those four agreed. A
// Playwright wheel event is a pixel delta, so each tick here is 138 px.
'use strict';

const fs = require('fs');

const NOTES_FILE = '/tmp/batch-site-notes';
const STATE_DIR = '/tmp/batch-site';
const OPEN_FILE = `${STATE_DIR}/open.json`;
const SHOT = '/tmp/review-screenshot.png';
const DETECT_JS = '/tmp/repo/banner-scan/detect.js';

const VIEWPORT = { width: 1440, height: 815 };
const CONTENT_TOP = 85;
const SCROLL_POINTER = { x: 720, y: 500 - CONTENT_TOP };
const WHEEL_PX = 138;
const WHEEL_TICKS = 25;
const WHEEL_SPACING_MS = 200;
const WARMUP_MS = 20000;
const NAV_TIMEOUT_MS = 25000;
// Parrot's click macro: move, 0.3 s, button down, 0.1 s, button up, and 1.5 s
// between two clicks of a path.
const CLICK_MOVE_WAIT_MS = 300;
const CLICK_HOLD_MS = 100;
const CLICK_GAP_MS = 1500;

const CONTEXT_OPTIONS = {
  viewport: VIEWPORT,
  // squid intercepts TLS with its own CA, as in GMT's templates.
  ignoreHTTPSErrors: true,
};

function stamp() {
  return String(BigInt(Date.now()) * 1000n).padStart(16, '0').slice(0, 16);
}

function note(id, text) {
  const line = `${stamp()} batch-site ${id} ${String(text).replace(/\s+/g, ' ')}\n`;
  try {
    fs.appendFileSync(NOTES_FILE, line);
  } catch (e) {
    console.log(`[batch-site] could not write a note: ${e}`);
  }
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, Math.max(0, ms)));
}

function short(e) {
  return String((e && e.message) || e).split('\n')[0].slice(0, 200);
}

function parseClicks(clicks) {
  if (!clicks) return [];
  return clicks.split(';').map((c) => {
    const [x, y] = c.split(',').map(Number);
    return { x, y: y - CONTENT_TOP };
  });
}

// The visit that is open: begun and not yet closed.
function readOpen() {
  try {
    return JSON.parse(fs.readFileSync(OPEN_FILE, 'utf-8'));
  } catch (e) {
    return null;
  }
}

function writeOpen(visit) {
  fs.mkdirSync(STATE_DIR, { recursive: true });
  fs.writeFileSync(OPEN_FILE, JSON.stringify(visit));
}

// The first stage that fails is the one reported.
function fail(visit, stage, reason) {
  if (!visit.failed) {
    visit.failed = `failed:${stage}`;
    visit.reason = reason;
    writeOpen(visit);
  }
  note(visit.id, `FAILED ${stage}: ${reason}`);
}

async function closeContext(context) {
  if (!context) return;
  try {
    await context.close();
  } catch (e) {
    console.log(`[batch-site] closing a context: ${short(e)}`);
  }
}

async function closeOpenVisit(context) {
  const open = readOpen();
  await closeContext(context);
  if (!open) return;
  try {
    fs.unlinkSync(OPEN_FILE);
  } catch (e) {
    // already gone
  }
  if (open.failed) {
    note(open.id, `RESULT ${open.failed} ${open.url} ${open.reason || ''}`);
  } else {
    note(open.id, `RESULT ok ${open.url}`);
  }
}

// Clicks relative to the start of the navigation, as Parrot's macro does them.
async function clickPath(page, clicks, clickAt, t0) {
  for (let i = 0; i < clicks.length; i++) {
    const due = i === 0 ? t0 + clickAt * 1000 : Date.now() + CLICK_GAP_MS;
    await sleep(due - Date.now());
    const c = clicks[i];
    await page.mouse.move(c.x, c.y);
    await sleep(CLICK_MOVE_WAIT_MS);
    await page.mouse.down();
    await sleep(CLICK_HOLD_MS);
    await page.mouse.up();
  }
}

// begin: close the previous visit, warm the cache, open a fresh context.
async function begin(browser, context, opts) {
  const visit = {
    id: `${opts.n}-${opts.variant}`,
    url: opts.url,
    variant: opts.variant,
    clicks: opts.clicks || '',
    clickAt: Number(opts.clickAt || 0),
  };
  await closeOpenVisit(context);
  writeOpen(visit);
  note(visit.id, `START ${visit.variant} ${visit.url}${visit.clicks ? ` clicks ${visit.clicks} at ${visit.clickAt}s` : ''}`);

  // The warmup: the page for 20 s in a context of its own, with the same
  // clicks, so that squid also holds what the page loads after the answer.
  let warm = null;
  try {
    warm = await browser.newContext(CONTEXT_OPTIONS);
    const wpage = await warm.newPage();
    const t0 = Date.now();
    try {
      await wpage.goto(visit.url, { waitUntil: 'commit', timeout: NAV_TIMEOUT_MS });
    } catch (e) {
      note(visit.id, `warmup navigation: ${short(e)}`);
    }
    if (visit.clicks) {
      try {
        await clickPath(wpage, parseClicks(visit.clicks), visit.clickAt, t0);
      } catch (e) {
        note(visit.id, `warmup clicks: ${short(e)}`);
      }
    }
    await sleep(t0 + WARMUP_MS - Date.now());
  } catch (e) {
    fail(visit, 'prepare', `warmup: ${short(e)}`);
  }
  await closeContext(warm);

  let fresh = null;
  let page = null;
  try {
    fresh = await browser.newContext(CONTEXT_OPTIONS);
    page = await fresh.newPage();
  } catch (e) {
    fail(visit, 'prepare', `new context: ${short(e)}`);
  }
  return { context: fresh, page };
}

// visit: navigate and click. The idle to 33 s is phase-clock.sh's.
async function visit(page) {
  const v = readOpen();
  if (!v) return;
  if (v.failed || !page) {
    console.log(`[batch-site] skipping the visit, ${v.failed || 'no page'}`);
    return;
  }
  const t0 = Date.now();
  try {
    const response = await page.goto(v.url, { waitUntil: 'commit', timeout: NAV_TIMEOUT_MS });
    v.status = response ? response.status() : null;
    writeOpen(v);
  } catch (e) {
    fail(v, 'visit', `navigation: ${short(e)}`);
    return;
  }
  if (v.clicks) {
    try {
      await clickPath(page, parseClicks(v.clicks), v.clickAt, t0);
    } catch (e) {
      fail(v, 'visit', `clicks: ${short(e)}`);
    }
  }
}

// shot: the review screenshot, and what the page shows, as a STATE note.
// detect.js is banner-scan's detector, run in the page's own scope. It only
// reads the DOM.
async function shot(page) {
  const v = readOpen();
  if (!v) return;
  for (const f of [SHOT, `${SHOT}.title`]) {
    try {
      fs.unlinkSync(f);
    } catch (e) {
      // not there
    }
  }
  if (!page) return;
  const state = { status: v.status ?? null };
  try {
    await page.screenshot({ path: SHOT, timeout: 15000 });
  } catch (e) {
    state.screenshot = short(e);
  }
  try {
    state.title = (await page.title()).slice(0, 120);
    fs.writeFileSync(`${SHOT}.title`, state.title);
    state.final_url = page.url().slice(0, 300);
    state.webdriver = await page.evaluate('navigator.webdriver');
    state.browser = page.context().browser().version();
  } catch (e) {
    state.page = short(e);
  }
  try {
    const src = fs.readFileSync(DETECT_JS, 'utf-8');
    const det = await Promise.race([
      page.evaluate(`${src}\n;detectBanner({})`),
      sleep(15000).then(() => ({ verdict: 'error', evidence: ['detect.js timed out'] })),
    ]);
    state.verdict = det.verdict;
    state.evidence = (det.evidence || []).slice(0, 3).map((s) => String(s).slice(0, 120));
    state.cmps = (det.cmps || []).slice(0, 4);
    state.bot_wall = det.bot_wall || '';
    state.blank = !!det.blank;
    state.scroll_locked = !!det.scroll_locked;
  } catch (e) {
    state.verdict = 'error';
    state.evidence = [short(e)];
  }
  note(v.id, `STATE ${JSON.stringify(state)}`);
}

// scroll: 25 ticks, tick i due i x 200 ms after the loop started.
async function scroll(page) {
  const v = readOpen();
  if (!v) return;
  if (v.failed || !page) {
    console.log(`[batch-site] skipping the scroll, ${v.failed || 'no page'}`);
    return;
  }
  // A tick is sent on its schedule and not awaited. Playwright's
  // mouse.wheel resolves only when the page has handled the event, and on a
  // busy page that took seconds: vimeo.com's 25 ticks took 14 to 17 s in a
  // test run on 2026-12-08, over the 7 s deadline. Parrot's X wheel events do
  // not wait for the page either. Playwright keeps the order of the events.
  const pending = [];
  let error = null;
  try {
    await page.mouse.move(SCROLL_POINTER.x, SCROLL_POINTER.y);
    const t0 = Date.now();
    for (let i = 1; i <= WHEEL_TICKS; i++) {
      pending.push(page.mouse.wheel(0, WHEEL_PX).catch((e) => { error = error || e; }));
      await sleep(t0 + i * WHEEL_SPACING_MS - Date.now());
    }
    // A little time for the last ticks, and no more: the phase has a deadline.
    await Promise.race([Promise.all(pending), sleep(1000)]);
  } catch (e) {
    error = error || e;
  }
  if (error) fail(v, 'scroll', short(error));
}

// end: after the last visit of a run.
async function end(context) {
  await closeOpenVisit(context);
  return { context: null, page: null };
}

module.exports = { begin, visit, shot, scroll, end, VIEWPORT, WHEEL_PX };

// From the shell, when common/phase-clock.sh finish reports that a measured
// phase ran over its deadline:
//
//   node /tmp/repo/playwright/batch-site.js overrun <phase>
//
// batch-site.sh fails the visit then, and so does this. The flow command that
// calls it has ignore-errors, so the run goes on.
if (require.main === module) {
  const [cmd, phase] = process.argv.slice(2);
  const v = readOpen();
  if (cmd === 'overrun' && v) {
    fail(v, phase || 'phase', `the ${phase} phase ran over its deadline`);
  }
}
