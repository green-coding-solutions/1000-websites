#!/usr/bin/env python3
"""Compare what the Parrot batches and their Playwright twins showed, visit by visit.

tools/batch.py generate --driver playwright writes playwright/batches/<name>-NN.yml
with the same sites, visits and clicks as parrot/batches/<name>-NN.yml. After
both have run, this pairs every visit of one with the same visit of the other:

    tools/compare-drivers.py --name tranco1000 \\
        --clicks sites_tranco_clicks.csv --out driver-compare/tranco1000

It reads the newest run of each batch file (its RESULT notes, and the STATE
notes that playwright/batch-site.js writes), takes the review screenshot of each
visit from the screenshot server, and writes

    visits.csv    one row per site and variant, both drivers, with the flags below
    sites.csv     one row per site: does any of its visits differ
    review.html   the pairs side by side, flagged ones first, for the eye check

WHAT COUNTS AS DIFFERENT. Parrot drives a real Firefox through X input and
cannot look into the page, so its side is the screenshot and the RESULT note.
The Playwright side also says what banner-scan/detect.js found in the page
after the visit. A visit is flagged when one of these holds:

    failed        one driver's RESULT is not ok and the other's is
    pw-wall       detect.js saw a bot wall or an error page in Playwright
    pw-blank      detect.js saw a blank page in Playwright
    pw-no-banner  the none visit: the click finder saw a banner (Parrot's
                  Firefox, the same machine image), detect.js in Playwright not
    pw-banner     an accept or reject visit: detect.js still sees a banner in
                  Playwright after the clicks, which answered it in the click
                  finder
    pw-elsewhere  Playwright ended on another host than the page
    looks         the two screenshots differ more than --looks-threshold

"looks" compares the screenshots at 1/10 scale in grey: the mean absolute
difference of the pixels, 0 for the same picture and 1 for black against white.
Parrot's screenshot is the whole 1440x900 window, so its toolbar (85 px) is cut
off first; Playwright's is the 1440x815 viewport. A carousel, a video or a
rotating ad differ between any two loads of a page, so "looks" alone is a
candidate for the eye check and not a finding. The review sheet puts the
flagged pairs first, and the column "review" in visits.csv is for the verdict.

Without --clicks the pw-no-banner and pw-banner flags are left out.
"""
import argparse
import csv
import html
import importlib.util
import json
import os
import re
import subprocess
import sys
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / 'tools'))
from submit import REPO_URL  # noqa: E402

_spec = importlib.util.spec_from_file_location('shotserver', REPO_ROOT / 'screenshot-server' / 'server.py')
_server = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_server)
derive_site = _server.derive_site

DRIVERS = ('parrot', 'playwright')
CONTENT_TOP = 85
SCALE = 10
NOTE = re.compile(r'^batch-site (\d+)-(none|accept|reject) (RESULT|STATE) (.*)$')
SHOT = re.compile(r'/shots/([^/"\']+)/(\d{8}T\d{6}Z)-(parrot|playwright)-([a-z0-9-]+)\.png')


# --- where the data comes from -------------------------------------------------

def gmt_token():
    token = os.environ.get('GMT_AUTH_TOKEN', '').strip()
    path = Path.home() / '.gmt' / 'token'
    if not token and path.exists():
        token = path.read_text(encoding='utf-8').strip()
    return token


class Api:
    """The GMT API, as tools/batch.py results uses it."""

    def __init__(self, base):
        self.base = base.rstrip('/')

    def get(self, path):
        request = urllib.request.Request(self.base + path)
        if token := gmt_token():
            request.add_header('X-Authentication', token)
        with urllib.request.urlopen(request, timeout=60) as response:
            body = response.read()
        if not body.strip():
            return []
        payload = json.loads(body)
        if not payload.get('success'):
            raise RuntimeError(f'{path}: {payload}')
        return payload['data']

    def newest_run(self, uri, filename):
        query = urllib.parse.urlencode({'uri': uri, 'filename': filename, 'limit': 20})
        for run in self.get(f'/v2/runs?{query}'):
            # id, name, uri, branch, created_at, invalid, filename, variables,
            # machine, commit, end_measurement, failed, ...
            if run[6] == filename and run[2] == uri:
                return {'id': run[0], 'created': run[4], 'end': run[10], 'failed': run[11]}
        return None

    def notes(self, run_id):
        return [n[2] for n in self.get(f'/v1/notes/{run_id}')]


class Db:
    """A GMT database through psql, for local runs: --dsn postgresql://..."""

    def __init__(self, dsn):
        self.dsn = dsn

    def query(self, sql, *params):
        args = ['psql', self.dsn, '-At', '-v', 'ON_ERROR_STOP=1']
        for i, p in enumerate(params):
            args += ['-v', f'p{i}={p}']
        # psql substitutes :'p0' only in what it reads, not in -c.
        out = subprocess.run(args, input=sql + ';\n', check=True, capture_output=True, text=True).stdout
        return json.loads(out) if out.strip() else None

    def newest_run(self, uri, filename):
        row = self.query("SELECT row_to_json(r) FROM (SELECT id, created_at AS created, end_measurement AS end, "
                         "failed FROM runs WHERE uri = :'p0' AND filename = :'p1' "
                         "ORDER BY created_at DESC LIMIT 1) r", uri, filename)
        return row

    def notes(self, run_id):
        return self.query("SELECT coalesce(json_agg(note ORDER BY time), '[]') FROM notes WHERE run_id = :'p0'",
                          run_id) or []


def parse_time(value):
    """created_at as the API or psql gives it, end_measurement in µs."""
    if value is None or value == '':
        return None
    if isinstance(value, (int, float)):
        return datetime.fromtimestamp(value / 1e6, timezone.utc)
    text = str(value).replace(' ', 'T')
    text = re.sub(r'([+-]\d\d)$', r'\1:00', text)
    dt = datetime.fromisoformat(text)
    return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def read_visits(source, uri, filename):
    """(position, variant) -> {'url', 'result', 'reason', 'state'} of the newest run."""
    run = source.newest_run(uri, filename)
    if not run:
        return None, {}
    visits = {}
    for text in source.notes(run['id']):
        m = NOTE.match(text)
        if not m:
            continue
        n, variant, kind, rest = int(m.group(1)), m.group(2), m.group(3), m.group(4)
        v = visits.setdefault((n, variant), {'url': '', 'result': '', 'reason': '', 'state': {}})
        if kind == 'RESULT':
            status, _, tail = rest.partition(' ')
            url, _, reason = tail.partition(' ')
            v.update(result=status, url=url, reason=reason)
        else:
            try:
                v['state'] = json.loads(rest)
            except json.JSONDecodeError:
                v['state'] = {'verdict': 'unreadable'}
    return run, visits


# --- screenshots ---------------------------------------------------------------

class Shots:
    def __init__(self, base, cache):
        self.base = base.rstrip('/')
        self.cache = cache
        self.listing = {}

    def entries(self, site):
        if site not in self.listing:
            try:
                with urllib.request.urlopen(f'{self.base}/site/{urllib.parse.quote(site)}', timeout=60) as r:
                    page = r.read().decode('utf-8', 'replace')
            except OSError:
                page = ''
            found = {}
            for m in SHOT.finditer(page):
                when = datetime.strptime(m.group(2), '%Y%m%dT%H%M%SZ').replace(tzinfo=timezone.utc)
                found[f'{m.group(1)}/{m.group(2)}-{m.group(3)}-{m.group(4)}.png'] = (when, m.group(3), m.group(4))
            self.listing[site] = found
        return self.listing[site]

    def find(self, url, driver, variant, start, end):
        """The newest shot of this page, driver and variant inside the run's time."""
        best = None
        for file, (when, drv, var) in self.entries(derive_site(url)).items():
            if drv == driver and var == f'firefox-{variant}' and start <= when <= end:
                if best is None or when > best[0]:
                    best = (when, file)
        return best[1] if best else ''

    def local(self, file):
        path = self.cache / file
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            with urllib.request.urlopen(f'{self.base}/shots/{file}', timeout=60) as r:
                path.write_bytes(r.read())
        return path


def looks_diff(parrot_png, playwright_png):
    from PIL import Image
    import numpy as np
    a = Image.open(parrot_png).convert('L')
    a = a.crop((0, CONTENT_TOP, a.width, a.height))
    b = Image.open(playwright_png).convert('L')
    size = (max(1, b.width // SCALE), max(1, b.height // SCALE))
    a = np.asarray(a.resize(size, Image.BILINEAR), dtype=float) / 255
    b = np.asarray(b.resize(size, Image.BILINEAR), dtype=float) / 255
    return float(abs(a - b).mean())


# --- the comparison ------------------------------------------------------------

def flags_of(variant, parrot, playwright, click_row, url, diff, threshold):
    flags = []
    p_ok, w_ok = parrot.get('result') == 'ok', playwright.get('result') == 'ok'
    if p_ok != w_ok:
        flags.append('failed')
    st = playwright.get('state') or {}
    if st.get('bot_wall'):
        flags.append('pw-wall')
    if st.get('blank'):
        flags.append('pw-blank')
    if click_row is not None and w_ok and st.get('verdict') not in (None, 'error', 'unreadable'):
        scan_banner = click_row.get('banner') == 'yes'
        if variant == 'none' and scan_banner and st.get('verdict') != 'banner':
            flags.append('pw-no-banner')
        if variant in ('accept', 'reject') and st.get('verdict') == 'banner':
            flags.append('pw-banner')
    final = st.get('final_url') or ''
    if final and urlsplit(final).hostname and urlsplit(final).hostname != urlsplit(url).hostname:
        flags.append('pw-elsewhere')
    if diff is not None and diff > threshold:
        flags.append('looks')
    return flags


def main():
    p = argparse.ArgumentParser(description=__doc__.split('\n', 1)[0],
                                formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    p.add_argument('--name', required=True, help='batch name, as given to tools/batch.py generate --name')
    p.add_argument('--clicks', help="banner-scan's click list, for the pw-no-banner and pw-banner flags")
    p.add_argument('--out', required=True, help='directory for visits.csv, sites.csv, review.html')
    p.add_argument('--shots', default='https://screenshot.sensationtech.com',
                   help='the screenshot server (default %(default)s)')
    p.add_argument('--api', default='https://api.green-coding.io')
    p.add_argument('--dsn', help='read runs and notes from this GMT database with psql instead of the API')
    p.add_argument('--uri', default=REPO_URL, help='the runs\' uri (default %(default)s)')
    p.add_argument('--looks-threshold', type=float, default=0.08,
                   help='mean grey difference above which a pair is flagged "looks" (default %(default)s)')
    args = p.parse_args()

    source = Db(args.dsn) if args.dsn else Api(args.api)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    shots = Shots(args.shots, out / 'shots')
    clicks = {}
    if args.clicks:
        with open(args.clicks, newline='', encoding='utf-8') as f:
            clicks = {r['url']: r for r in csv.DictReader(f)}

    pairs = sorted(REPO_ROOT.glob(f'parrot/batches/{args.name}-[0-9][0-9].yml'))
    if not pairs:
        sys.exit(f'no parrot/batches/{args.name}-NN.yml')
    rows = []
    for parrot_file in pairs:
        rel_p = parrot_file.relative_to(REPO_ROOT).as_posix()
        rel_w = f'playwright/batches/{parrot_file.name}'
        runs, visits = {}, {}
        for driver, rel in (('parrot', rel_p), ('playwright', rel_w)):
            runs[driver], visits[driver] = read_visits(source, args.uri, rel)
            if runs[driver] is None:
                print(f'{rel}: no run yet', file=sys.stderr)
        if not all(runs.values()):
            continue
        window = {}
        for driver, run in runs.items():
            start = parse_time(run['created'])
            end = parse_time(run['end']) or datetime.now(timezone.utc)
            window[driver] = (start, end)
        for key in sorted(set(visits['parrot']) | set(visits['playwright'])):
            n, variant = key
            pv, wv = visits['parrot'].get(key, {}), visits['playwright'].get(key, {})
            url = pv.get('url') or wv.get('url')
            files = {d: shots.find(url, d, variant, *window[d]) for d in DRIVERS}
            diff = None
            if all(files.values()):
                try:
                    diff = round(looks_diff(shots.local(files['parrot']), shots.local(files['playwright'])), 4)
                except (OSError, ValueError) as e:
                    print(f'{url} {variant}: {e}', file=sys.stderr)
            st = wv.get('state') or {}
            row = {
                'position': n, 'variant': variant, 'url': url,
                'parrot_result': pv.get('result', 'missing'), 'parrot_reason': pv.get('reason', ''),
                'playwright_result': wv.get('result', 'missing'), 'playwright_reason': wv.get('reason', ''),
                'pw_status': st.get('status', ''), 'pw_verdict': st.get('verdict', ''),
                'pw_evidence': ' | '.join(st.get('evidence') or []), 'pw_bot_wall': st.get('bot_wall', ''),
                'pw_final_url': st.get('final_url', ''), 'pw_title': st.get('title', ''),
                'scan_banner': (clicks.get(url) or {}).get('banner', ''),
                'diff': '' if diff is None else diff,
                'parrot_shot': files['parrot'], 'playwright_shot': files['playwright'],
                'batch': parrot_file.stem, 'review': '',
            }
            row['flags'] = ' '.join(flags_of(variant, pv, wv, clicks.get(url) if args.clicks else None,
                                             url, diff, args.looks_threshold))
            rows.append(row)

    fields = ['position', 'url', 'variant', 'flags', 'diff', 'parrot_result', 'playwright_result',
              'scan_banner', 'pw_verdict', 'pw_evidence', 'pw_bot_wall', 'pw_status', 'pw_final_url',
              'pw_title', 'parrot_reason', 'playwright_reason', 'parrot_shot', 'playwright_shot', 'batch', 'review']
    with open(out / 'visits.csv', 'w', newline='', encoding='utf-8') as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction='ignore')
        w.writeheader()
        w.writerows(rows)

    sites = {}
    for r in rows:
        s = sites.setdefault(r['url'], {'position': r['position'], 'url': r['url'], 'visits': 0, 'flagged': 0, 'flags': set()})
        s['visits'] += 1
        if r['flags']:
            s['flagged'] += 1
            s['flags'].update(r['flags'].split())
    with open(out / 'sites.csv', 'w', newline='', encoding='utf-8') as f:
        w = csv.writer(f)
        w.writerow(['position', 'url', 'visits', 'flagged_visits', 'flags'])
        for s in sorted(sites.values(), key=lambda s: s['position']):
            w.writerow([s['position'], s['url'], s['visits'], s['flagged'], ' '.join(sorted(s['flags']))])

    write_review(out / 'review.html', rows, args.shots)

    counts = {}
    for r in rows:
        for flag in r['flags'].split():
            counts[flag] = counts.get(flag, 0) + 1
    flagged_sites = sum(1 for s in sites.values() if s['flagged'])
    print(f'{len(rows)} visits of {len(sites)} sites compared, {sum(1 for r in rows if r["flags"])} visits '
          f'and {flagged_sites} sites flagged', file=sys.stderr)
    for flag, c in sorted(counts.items(), key=lambda kv: -kv[1]):
        print(f'  {flag:14s} {c}', file=sys.stderr)
    print(f'written to {out}/visits.csv, sites.csv, review.html', file=sys.stderr)
    return 0


def write_review(path, rows, base):
    rows = sorted(rows, key=lambda r: (not r['flags'], -(r['diff'] or 0) if r['diff'] != '' else 0, r['position']))
    parts = ['<!DOCTYPE html><html><head><meta charset="utf-8"><title>Parrot and Playwright, visit by visit</title>',
             '<style>body{font:14px sans-serif;margin:1em}figure{display:inline-block;margin:0 .5em 0 0;width:48%}'
             'img{width:100%;border:1px solid #ccc}.v{margin:1.5em 0;border-top:2px solid #888;padding-top:.5em}'
             '.f{color:#b00;font-weight:bold}</style></head><body>',
             f'<h1>Parrot and Playwright, visit by visit</h1><p>{len(rows)} visits, flagged first.</p>']
    for r in rows:
        head = (f'{r["position"]} {html.escape(r["url"])} <b>{r["variant"]}</b> '
                f'<span class="f">{html.escape(r["flags"])}</span> diff {r["diff"]}<br>'
                f'Parrot {html.escape(r["parrot_result"])} {html.escape(r["parrot_reason"])}, '
                f'Playwright {html.escape(r["playwright_result"])} {html.escape(r["playwright_reason"])}, '
                f'HTTP {r["pw_status"]}, detect.js {html.escape(str(r["pw_verdict"]))}: '
                f'{html.escape(r["pw_evidence"])[:300]}')
        figs = ''
        for d in DRIVERS:
            file = r[f'{d}_shot']
            img = (f'<a href="{html.escape(base)}/shots/{html.escape(file)}">'
                   f'<img loading="lazy" src="{html.escape(base)}/shots/{html.escape(file)}"></a>'
                   if file else '<p>no screenshot</p>')
            figs += f'<figure><figcaption>{d}</figcaption>{img}</figure>'
        parts.append(f'<div class="v" id="v{r["position"]}-{r["variant"]}"><p>{head}</p>{figs}</div>')
    parts.append('</body></html>')
    path.write_text('\n'.join(parts), encoding='utf-8')


if __name__ == '__main__':
    sys.exit(main())
