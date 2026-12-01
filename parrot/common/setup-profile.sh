#!/usr/bin/env bash
# Build a browser profile that talks to the squid caching proxy and trusts the
# certificates squid mints for the sites it bumps.
#
#   setup-profile.sh firefox /tmp/parrot-profile-measure
#   setup-profile.sh chrome  /tmp/parrot-profile-measure
#
# Run once per profile, before the browser is started. common/warmup.sh calls it
# a second time for its own throwaway profile.
#
# WHY THE CERTIFICATE WORK IS NEEDED
#
# greencoding/squid_reverse_proxy is a MITM cache: it terminates TLS, signs a
# certificate for the site on the fly, and serves the response from its own
# store. The GMT playwright templates get away with ignoring that, because
# Playwright is launched with ignoreHTTPSErrors. A real browser has no such
# switch that is safe to use - Firefox has no "ignore all certificate errors"
# pref at all - so the proxy's signing certificate has to be a trust anchor in
# the browser's own NSS database. That is what certutil does below.
#
# The certificate in websites/squid-ca.crt is an INTERMEDIATE ("Enterprise
# Subordinate CA"), not a self-signed root, and squid sends only the leaf plus
# this one. NSS is happy to anchor a chain at a non-self-signed certificate that
# is marked trusted, which is why the trust flags matter and why the check at
# the end of this script exists: a certificate that is present but not trusted
# fails exactly like one that was never imported, and it fails as a blank error
# page halfway through a measured phase rather than here.
set -euo pipefail

BROWSER="${1:-}"
PROFILE="${2:-}"

if [[ -z "$BROWSER" || -z "$PROFILE" ]]; then
    echo "usage: setup-profile.sh <firefox|chrome> <profile-dir>" >&2
    exit 2
fi

# Set from __GMT_VAR_PAGE__ in the usage_scenario. Firefox reaches it through
# the home page pref written below; Chrome through --homepage on its command
# line, so for Chrome this is only used to fail early if it is missing.
: "${PARROT_URL:?PARROT_URL is not set - the usage_scenario must pass __GMT_VAR_PAGE__ into the container environment}"

PROXY_HOST="${PARROT_PROXY_HOST:-squid}"
PROXY_PORT="${PARROT_PROXY_PORT:-3128}"
CA_FILE="${PARROT_CA:-/tmp/repo/parrot/squid-ca.crt}"
CA_NICK='GMT squid bump CA'

log() { printf '[setup-profile] %s\n' "$*"; }

[[ -f "$CA_FILE" ]] || { echo "[setup-profile] CA file not found: $CA_FILE" >&2; exit 1; }

# Create an NSS database in DIR if it has none, then (re)import the CA as a
# trust anchor. The delete is unconditional and its failure ignored, so that
# re-running this script cannot end up with two entries under one nickname.
import_ca() {
    local db="$1" trust="$2"
    mkdir -p "$db"
    if [[ ! -f "${db}/cert9.db" ]]; then
        certutil -N --empty-password -d "sql:${db}"
    fi
    certutil -D -n "$CA_NICK" -d "sql:${db}" >/dev/null 2>&1 || true
    certutil -A -n "$CA_NICK" -t "$trust" -d "sql:${db}" -i "$CA_FILE"

    if ! certutil -L -d "sql:${db}" | grep -qF "$CA_NICK"; then
        echo "[setup-profile] FATAL: ${CA_NICK} is not in ${db} after import" >&2
        exit 1
    fi
    log "trusted ${CA_NICK} in ${db} (${trust})"
}

case "$BROWSER" in
firefox)
    mkdir -p "$PROFILE"
    # "CT,c,c": trusted CA for TLS server and client auth. Anything less and
    # Firefox knows the certificate but will not build a chain to it.
    import_ca "$PROFILE" "CT,c,c"

    # user.js is re-read on every start and overrides prefs.js, so this file is
    # the whole configuration and a half-written prefs.js from a killed run
    # cannot survive into the next one.
    #
    # Two groups of prefs, and the distinction is worth keeping when editing:
    #
    #   1. Prefs that MAKE THE SCENARIO WORK - the proxy and the home page.
    #      Everything the measured phase does depends on these.
    #   2. Prefs that REMOVE BACKGROUND NETWORK TRAFFIC AND FIRST-RUN UI -
    #      updates, telemetry, safe-browsing list downloads, captive portal
    #      probes, the welcome tour. Each of these would otherwise fetch over
    #      the same proxy during the measured window, land in the energy figure,
    #      and do so on a schedule nobody controls. The welcome tour additionally
    #      steals the first tab, so the measured Alt+Home would navigate a tab
    #      that is not the one on screen.
    #
    # DNS-over-HTTPS is switched off (trr.mode 5) because a proxied browser does
    # not resolve names itself - squid does - and leaving DoH on adds a second,
    # unproxied network path that only sometimes runs.
    #
    # PARROT_CONSENT picks the consent add-ons from parrot/firefox/ that go
    # into the profile, see the block after the prefs:
    #   none (or unset)          no add-on
    #   consent-o-matic          Consent-O-Matic, answers banners with reject
    #   idcac                    I still don't care about cookies, accepts or hides
    #   consent-o-matic+idcac    both
    consent="${PARROT_CONSENT:-none}"
    python3 - "$PROFILE/user.js" "$PARROT_URL" "$PROXY_HOST" "$PROXY_PORT" "$consent" <<'PY'
import json, sys

path, url, proxy_host, proxy_port, consent = sys.argv[1:6]

prefs = [
    # 1. the scenario itself
    ("browser.startup.homepage",                        url),
    ("browser.startup.page",                            1),
    ("network.proxy.type",                              1),
    ("network.proxy.http",                              proxy_host),
    ("network.proxy.http_port",                         int(proxy_port)),
    ("network.proxy.ssl",                               proxy_host),
    ("network.proxy.ssl_port",                          int(proxy_port)),
    ("network.proxy.share_proxy_settings",              True),
    ("network.proxy.no_proxies_on",                     ""),
    ("network.trr.mode",                                5),

    # 2. no background network, no first-run UI
    #
    # termsofuse.*: Firefox 155 opens a MODAL "Welcome to Firefox / Terms of
    # Use" panel over the content area on first run and will not let anything
    # through until it is dismissed. It was measured here: without these three
    # prefs the browser comes up on the new tab page with the panel on top, and
    # Alt+Home in the measured phase does nothing at all. The failure is silent -
    # the phase still runs, still takes 5 s and still produces a number.
    # bypassNotification alone is the documented switch; acceptedVersion is set
    # to the shipped termsofuse.currentVersion as well, so that a Firefox which
    # ignores the bypass still considers the terms accepted.
    ("termsofuse.bypassNotification",                   True),
    ("termsofuse.acceptedVersion",                      4),
    ("datareporting.policy.dataSubmissionPolicyBypassNotification", True),
    ("app.update.auto",                                 False),
    ("app.update.enabled",                              False),
    ("browser.shell.checkDefaultBrowser",               False),
    ("browser.startup.homepage_override.mstone",        "ignore"),
    ("browser.aboutwelcome.enabled",                    False),
    ("startup.homepage_welcome_url",                    ""),
    ("startup.homepage_welcome_url.additional",         ""),
    ("browser.uitour.enabled",                          False),
    ("browser.newtabpage.activity-stream.feeds.telemetry", False),
    ("browser.newtabpage.activity-stream.telemetry",    False),
    ("browser.ping-centre.telemetry",                   False),
    ("datareporting.policy.dataSubmissionEnabled",      False),
    ("datareporting.healthreport.uploadEnabled",        False),
    ("toolkit.telemetry.enabled",                       False),
    ("toolkit.telemetry.unified",                       False),
    ("toolkit.telemetry.archive.enabled",               False),
    ("browser.safebrowsing.malware.enabled",            False),
    ("browser.safebrowsing.phishing.enabled",           False),
    ("browser.safebrowsing.downloads.enabled",          False),
    ("browser.safebrowsing.update.enabled",             False),
    ("network.captive-portal-service.enabled",          False),
    ("network.connectivity-service.enabled",            False),
    ("browser.region.update.enabled",                   False),
    ("browser.region.network.url",                      ""),
    ("browser.search.suggest.enabled",                  False),
    ("browser.urlbar.suggest.searches",                 False),
    ("browser.urlbar.suggest.quicksuggest.sponsored",   False),
    ("extensions.getAddons.cache.enabled",              False),
    ("extensions.update.enabled",                       False),
    ("extensions.pocket.enabled",                       False),
    ("dom.push.enabled",                                False),
    ("dom.webnotifications.enabled",                    False),
    ("signon.rememberSignons",                          False),
    ("browser.sessionstore.resume_from_crash",          False),
    ("browser.tabs.warnOnClose",                        False),
    ("browser.warnOnQuit",                              False),

    # 3. Firefox 155 features seen on screen or in the profile on 2026-11-25,
    # with the prefs above already set. The translations panel opened over
    # every German page, the new tab page fetched weather, sponsored tiles, a
    # picture of the day and games from Mozilla's servers, and the OpenH264
    # plugin was downloaded. Each of these is traffic or UI that no page asked
    # for. App updates and studies are switched off by policy instead, see
    # common/firefox-policies.sh, because 155 ignores the old update prefs.
    ("browser.translations.enable",                     False),
    ("browser.translations.automaticallyPopup",         False),
    ("browser.newtabpage.enabled",                      False),
    ("browser.newtabpage.activity-stream.feeds.topsites", False),
    ("browser.newtabpage.activity-stream.feeds.section.topstories", False),
    ("browser.newtabpage.activity-stream.feeds.system.topstories", False),
    ("browser.newtabpage.activity-stream.feeds.weatherfeed", False),
    ("browser.newtabpage.activity-stream.showSponsored", False),
    ("browser.newtabpage.activity-stream.showSponsoredTopSites", False),
    ("browser.newtabpage.activity-stream.showWeather",  False),
    ("browser.topsites.contile.enabled",                False),
    ("media.gmp-manager.updateEnabled",                 False),
    ("app.normandy.enabled",                            False),
    ("app.shield.optoutstudies.enabled",                False),
    ("messaging-system.rsexperimentloader.enabled",     False),
    ("extensions.systemAddon.update.enabled",           False),
    ("browser.ml.enable",                               False),
    # A page that touches the speech API gets a "Speech Dispatcher library is
    # missing" bar over its top, 57 px of viewport, because the image has no
    # speech-dispatcher. Seen by banner-scan/ on nytimes.com, ebay.de and
    # others. Firefox 155's SpeechDispatcherParent.sys.mjs checks this pref.
    ("media.webspeech.synth.dont_notify_on_error",      True),
    # A page that asks for DRM (Spotify, Prime Video, SoundCloud, CNN, Cisco
    # and others) gets a "You must enable DRM" bar, 57 px of viewport, because
    # Widevine is never downloaded with the GMP updates off. Seen by
    # banner-scan/find-clicks.py on 19 of the 1000 sites. With this pref
    # EncryptedMediaParent.sys.mjs of Firefox 155 shows no EME bar at all.
    ("browser.eme.ui.enabled",                          False),
    # Permission prompts and the downloads panel. The screenshot review of
    # 2026-11-30 found the prompt "Allow www.ups.com to access your
    # location?" under the address bar in every visit of ups.com, the same
    # on globo.com and amap.com, and the downloads panel open on dcinside.com
    # after the page started a download by itself. The value 2 answers a
    # permission request with "block" without asking, as a visitor who once
    # chose "always block" would see it.
    ("permissions.default.geo",                         2),
    ("permissions.default.camera",                      2),
    ("permissions.default.microphone",                  2),
    ("permissions.default.xr",                          2),
    ("permissions.default.desktop-notification",        2),
    ("browser.download.alwaysOpenPanel",                False),
]

# Add-ons dropped into <profile>/extensions/ are in the profile scope, which
# Firefox installs but leaves disabled until the user confirms. Scope 0 in
# autoDisableScopes enables them without asking. The add-on keeps its MV3 host
# permission <all_urls>: checked in extension-preferences.json of a profile
# built this way.
if consent in ("consent-o-matic", "idcac", "consent-o-matic+idcac"):
    prefs += [
        ("extensions.autoDisableScopes",                0),
        ("extensions.enabledScopes",                    15),
    ]
elif consent != "none":
    sys.exit(f"[setup-profile] unknown PARROT_CONSENT={consent!r} "
             "(expected none, consent-o-matic, idcac or consent-o-matic+idcac)")

with open(path, "w", encoding="utf-8") as fh:
    fh.write("// Written by websites/common/setup-profile.sh. Do not edit by hand.\n")
    for name, value in prefs:
        fh.write(f"user_pref({json.dumps(name)}, {json.dumps(value)});\n")
PY
    log "wrote $PROFILE/user.js (homepage ${PARROT_URL}, proxy ${PROXY_HOST}:${PROXY_PORT})"

    # Consent-O-Matic 1.1.5 (CAVI, Aarhus University, MIT licence), the signed
    # build from addons.mozilla.org, pinned by checksum. The file name has to
    # be the add-on's id for Firefox to pick it up from the profile.
    #
    # A profile built here is not ready to measure with yet: on its first start
    # the add-on opens its options page in a new tab and downloads its rules
    # from GitHub. common/make-template-profile.sh does that first start once,
    # and common/fresh-profile.sh copies the result for every site.
    install_xpi() {
        local xpi="$1" want="$2" id="$3" label="$4" have
        have="$(sha256sum "$xpi" | cut -d' ' -f1)"
        if [[ "$have" != "$want" ]]; then
            echo "[setup-profile] FATAL: $xpi has sha256 $have, expected $want" >&2
            exit 1
        fi
        mkdir -p "$PROFILE/extensions"
        cp "$xpi" "$PROFILE/extensions/${id}.xpi"
        log "installed ${label} into $PROFILE/extensions"
    }
    if [[ "$consent" == consent-o-matic* ]]; then
        install_xpi "${PARROT_COM_XPI:-/tmp/repo/parrot/firefox/consent-o-matic-1.1.5.xpi}" \
            a2119abc329638d6e7af1ab4e5548a348465e02eec11de08dee0af84919923dc \
            'gdpr@cavi.au.dk' 'Consent-O-Matic 1.1.5'
    fi
    # I still don't care about cookies 1.1.9 (OhMyGuus, GPL-3.0), the signed
    # build from addons.mozilla.org, pinned by checksum. Its rules are inside
    # the add-on and it opens no tab on its first start. It talks to its server
    # only when a user reports a site by hand. Unlike Consent-O-Matic it does
    # not refuse consent: it hides banners, accepts them where hiding breaks the
    # page, and blocks some banner scripts from loading at all.
    if [[ "$consent" == *idcac ]]; then
        install_xpi "${PARROT_IDCAC_XPI:-/tmp/repo/parrot/firefox/idcac-1.1.9.xpi}" \
            42922f61cfc53e2103e492ddbe5736caf503d9dad4a88690efc4c64dac10d5c7 \
            'idcac-pub@guus.ninja' 'I still dont care about cookies 1.1.9'
    fi
    ;;

chrome)
    # Chrome does not read a per-profile certificate store. On Linux it reads
    # the user's shared NSS database at ~/.pki/nssdb, so the import is global
    # and both the warmup profile and the measured profile get it from one call.
    # "C,,": trusted CA for TLS server auth, which is all Chrome consults here.
    import_ca "${HOME}/.pki/nssdb" "C,,"

    # Everything else Chrome needs - proxy, home page, no first run - is on its
    # command line, in the macros' startcommand. Nothing is written into the
    # profile, deliberately: Chrome protects `homepage` with a MAC in Secure
    # Preferences and silently reverts values it did not write itself, so a
    # seeded Preferences file is not a reliable way to set it.
    mkdir -p "$PROFILE"
    log "prepared $PROFILE (Chrome takes proxy and home page from its command line)"
    ;;

*)
    echo "[setup-profile] unknown browser: $BROWSER (expected firefox or chrome)" >&2
    exit 2
    ;;
esac
