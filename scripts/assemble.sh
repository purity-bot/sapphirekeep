#!/usr/bin/env bash
# sapphirekeep · put the published site together for GitHub Pages (3.24.5)
# Your site (Publish → Website folder, from the main app) goes in site/ (unzipped) or site.zip; the Alpha site (Publish →
# Website folder, from the Alpha app) goes in alpha/ or alpha.zip. This copies them to _site/ and _site/alpha/, checks that
# each is the right build, and checks the addresses inside them (Supabase, the Alpha invite links) against this Pages address.
set -euo pipefail
OUT="${OUT_DIR:-_site}"; BASE="${BASE_URL:-}"; BASE="${BASE%/}"
say() { echo "$1"; if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >> "$GITHUB_STEP_SUMMARY"; fi; }
warn() { echo "::warning::$1"; if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "- ⚠️ $1" >> "$GITHUB_STEP_SUMMARY"; fi; }
rm -rf "$OUT"; mkdir -p "$OUT"
# place one exported site: a folder or a .zip; a zip with a single top folder is unwrapped
place() {
  local name="$1" dest="$2" tmp
  if [ -f "$name/index.html" ]; then mkdir -p "$dest"; cp -R "$name"/. "$dest"/; return 0; fi
  if [ -f "$name.zip" ]; then
    tmp="$(mktemp -d)"; unzip -q "$name.zip" -d "$tmp"
    if [ ! -f "$tmp/index.html" ]; then local inner; inner="$(dirname "$(find "$tmp" -maxdepth 3 -name index.html -print | awk '{ print length, $0 }' | sort -n | head -1 | cut -d' ' -f2-)")"; [ -f "$inner/index.html" ] || { rm -rf "$tmp"; return 1; }; tmp_src="$inner"; else tmp_src="$tmp"; fi
    mkdir -p "$dest"; cp -R "$tmp_src"/. "$dest"/; rm -rf "$tmp"; return 0
  fi
  return 1
}
# 3.25.3: with only the Alpha build (no site/), the main address shows the kit's coming-soon page
HERE="$(cd "$(dirname "$0")" && pwd)"
if ! place site "$OUT"; then
  if [ -f alpha/index.html ] || [ -f alpha.zip ]; then
    [ -f "$HERE/coming-soon.html" ] || { say "No site and no coming-soon page (scripts/coming-soon.html is missing)."; exit 1; }
    cp "$HERE/coming-soon.html" "$OUT/index.html"; say "Site: the coming-soon page (only the Alpha build is public)."
  else say "No site to publish: put your exported site in site/ (unzipped) or site.zip, or only the Alpha build in alpha/ (see PUBLISHING.md)."; exit 1; fi
fi
has_alpha=0; if [ -d "$OUT/alpha" ]; then warn "Your site has its own alpha/ folder; it is replaced by the Alpha build."; rm -rf "$OUT/alpha"; fi
if place alpha "$OUT/alpha"; then has_alpha=1; fi
touch "$OUT/.nojekyll"
# 3.25.2: the music is stored once. The Alpha build may leave out media files the main site has: a build that can share
# (3.25.2 or later) is tagged to play the main site's copy (../media/), an older one gets the files copied in here.
if [ "$has_alpha" = 1 ]; then python3 - "$OUT" <<'PY' || exit 1
import filecmp, os, re, shutil, sys
out = sys.argv[1]; al = os.path.join(out, 'alpha'); summ = os.environ.get('GITHUB_STEP_SUMMARY')
def say(m):
    print(m)
    if summ: open(summ, 'a').write(m + '\n')
page = open(os.path.join(al, 'index.html'), encoding='utf-8').read()
blk = re.search(r'<script type="application/json" id="sk-data">(.*?)</script>', page, re.S)
refs = set(re.findall(r'"(media/[\w.-]+)"', blk.group(1))) if blk else set()
swp = os.path.join(al, 'sw.js')   # the worker's precache list names every file the export packed, display-size covers too
if os.path.isfile(swp): refs |= set(re.findall(r'"(media/[\w.-]+)"', open(swp, encoding='utf-8').read()))
refs |= {r[:-4] + '-d.jpg' for r in refs if re.fullmatch(r'media/cov[a-z0-9]+\.jpg', r) and (os.path.isfile(os.path.join(out, r[:-4] + '-d.jpg')) or os.path.isfile(os.path.join(al, r[:-4] + '-d.jpg')))}
refs = sorted(refs)
need = [r for r in refs if not os.path.isfile(os.path.join(al, r))]
gone = [r for r in need if not os.path.isfile(os.path.join(out, r))]
if gone: say(f"❌ The Alpha build needs {len(gone)} media file(s) that neither alpha/ nor site/ has (for example {gone[0]}). Export both again and add them."); sys.exit(1)
can_share = 'sk-media-base' in page and os.path.isfile(os.path.join(al, 'sw.js')) and 'const SHARED_MEDIA = false' in open(os.path.join(al, 'sw.js'), encoding='utf-8').read()
same = [r for r in refs if r not in need and os.path.isfile(os.path.join(out, r)) and filecmp.cmp(os.path.join(al, r), os.path.join(out, r), shallow=False)]
if can_share and refs and all(r in need or r in same for r in refs):
    for r in same: os.remove(os.path.join(al, r))
    md = os.path.join(al, 'media')
    if os.path.isdir(md) and not os.listdir(md): os.rmdir(md)
    page = re.sub(r'<head([^>]*)>', lambda m: m.group(0) + '<meta name="sk-media-base" content="../">', page, count=1)
    open(os.path.join(al, 'index.html'), 'w', encoding='utf-8').write(page)
    sw = open(os.path.join(al, 'sw.js'), encoding='utf-8').read().replace('const SHARED_MEDIA = false', 'const SHARED_MEDIA = true', 1)
    sw = re.sub(r'"media/([\w.-]+)"', r'"../media/\1"', sw)
    open(os.path.join(al, 'sw.js'), 'w', encoding='utf-8').write(sw)
    say(f'Alpha: plays the main site’s copy of {len(refs)} media file(s), so they are stored once.')
elif need:
    for r in need: os.makedirs(os.path.dirname(os.path.join(al, r)), exist_ok=True); shutil.copy2(os.path.join(out, r), os.path.join(al, r))
    say(f'Alpha: {len(need)} media file(s) copied in from the main site (export the Alpha site again from 3.25.2 or later to store them once).')
PY
fi
# read each page's build marker and settings
python3 - "$OUT" "$has_alpha" "$BASE" <<'PY' || exit 1
import json, os, re, sys
out, has_alpha, base = sys.argv[1], sys.argv[2] == '1', sys.argv[3].rstrip('/')
summ = os.environ.get('GITHUB_STEP_SUMMARY')
def say(m):
    print(m)
    if summ: open(summ, 'a').write(m + '\n')
def warn(m):
    print('::warning::' + m)
    if summ: open(summ, 'a').write('- ⚠️ ' + m + '\n')
def read(folder):
    h = open(os.path.join(folder, 'index.html'), encoding='utf-8').read()
    m = re.search(r'<meta name="sk-build" content="(alpha|beta|public) (\d+) ([\w.]+)">', h)
    d = re.search(r'<script type="application/json" id="sk-data">\s*(.*?)\s*</script>', h, re.S)
    data = {}
    if d:
        try: data = json.loads(d.group(1))
        except Exception: warn(f'{folder}: the saved site data could not be read')
    S = data.get('site', {}) if isinstance(data, dict) else {}
    return {'channel': m.group(1) if m else None, 'gen': int(m.group(2)) if m else None, 'version': m.group(3) if m else None,
            'supabase': ((S.get('social') or {}).get('url') or '').rstrip('/'), 'anon': ((S.get('social') or {}).get('anonKey') or '').strip(), 'alpha_url': ((S.get('alpha') or {}).get('url') or ''),
            'sw': os.path.exists(os.path.join(folder, 'sw.js')), 'size': sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(folder) for f in fs)}
site = read(out)
landing = '<meta name="sk-landing"' in open(os.path.join(out, 'index.html'), encoding='utf-8').read()
bad = False
if landing: pass
elif site['channel'] is None: warn('The site was exported from a build older than 3.24.5 (no build marker); publishing it anyway.')
elif site['channel'] == 'alpha': say('❌ site/ holds the Alpha build. Export your site from the main app (sapphirekeep.v.html) and put that in site/.'); bad = True
if not landing: say(f"Site: {site['channel'] or 'unknown'} build {site['version'] or ''}, {site['size'] / 1e6:.1f} MB{' with its offline worker' if site['sw'] else ''}")
if not site['supabase'] and not landing: warn('The site has no Supabase project connected, so accounts, comments and ratings stay off. Dev tools → Comments & ratings → Connect Supabase, then export again.')
if has_alpha:
    al = read(os.path.join(out, 'alpha'))
    if al['channel'] not in (None, 'alpha'): say(f"❌ alpha/ holds the {al['channel']} build. Export the Alpha site from sapphirekeep.alpha.html and put that in alpha/."); bad = True
    elif al['channel'] is None: warn('The Alpha site was exported from a build older than 3.24.5 (no build marker); publishing it anyway.')
    say(f"Alpha: round {al['gen'] if al['gen'] is not None else '?'}, build {al['version'] or ''}, {al['size'] / 1e6:.1f} MB{' with its own offline worker' if al['sw'] else ''}")
    if al['gen'] is not None and os.environ.get('GITHUB_OUTPUT'): open(os.environ['GITHUB_OUTPUT'], 'a').write(f"alpha_gen={al['gen']}\n")
    if site['supabase'] and al['supabase'] and site['supabase'] != al['supabase']: warn(f"The site and the Alpha build use different Supabase projects ({site['supabase']} and {al['supabase']}).")
    if not al['supabase']: warn('The Alpha site has no Supabase project connected, so the invite door can’t check codes. Connect Supabase in the Alpha app’s Dev tools, then export again.')
    for who in (site, al):
        if base and who['alpha_url'] and who['alpha_url'].rstrip('/') != base + '/alpha': warn(f"Invite links point to {who['alpha_url']}; this Pages site serves the Alpha build at {base}/alpha/. Set Dev tools → Alpha → address and export again.")
    # 3.27.1 the coming-soon page asks the Alpha's own Supabase project whether the Alpha is open to everyone (the public key only)
    if landing:
        if re.fullmatch(r'https://[a-z0-9]{10,40}\.supabase\.co', al['supabase'] or '') and re.fullmatch(r'[A-Za-z0-9._-]{20,400}', al['anon'] or ''):
            ip = os.path.join(out, 'index.html'); h = open(ip, encoding='utf-8').read()
            h = h.replace('<meta name="sk-landing" content="coming-soon">', f'<meta name="sk-landing" content="coming-soon">\n<meta name="sk-alpha-server" content="{al["supabase"]} {al["anon"]}">', 1)
            open(ip, 'w', encoding='utf-8').write(h); say('Coming-soon page: shows when the Alpha is open to everyone.')
        elif al['supabase']: warn('The coming-soon page can only check whether the Alpha is open to everyone with a project address like https://abcd.supabase.co; it shows the invite card.')
    if base and not site['alpha_url'] and not al['alpha_url'] and not landing: warn(f'No Alpha address is set, so invites point at the file. Set Dev tools → Alpha → address to {base}/alpha/ and export again.')
else:
    say('Alpha: none this time (add alpha/ or alpha.zip to publish it at /alpha/).')
total = sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(out) for f in fs)
if total > 950e6: warn(f'The whole site is {total / 1e6:.0f} MB; GitHub Pages allows 1 GB.')
if base: say(f'Address: {base}/' + (f' · Alpha: {base}/alpha/' if has_alpha else ''))
sys.exit(1 if bad else 0)
PY
