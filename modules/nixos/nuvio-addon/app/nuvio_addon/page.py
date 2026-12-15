"""The setup page (webtor.davhau.com/setup/, behind pocket-id; nginx passes
the signed-in account as X-Nuvio-Account): what Nuvio is, how to install
it, the person's own short link (large, copy button, QR code as inline
SVG, a stremio:// tap link), settings, use, troubleshooting. Admins also
see every account with its last use and can revoke or restore it.
Everything is rendered here: no external CSS, JS or images."""

from __future__ import annotations

import base64
import hashlib
import html
import time
from urllib.parse import quote

import segno

COPY_JS = (
    "document.querySelectorAll('[data-copy]').forEach(function(b){var l=b.textContent;b.addEventListener('click',function(){"
    "var t=document.getElementById(b.getAttribute('data-copy')).textContent.trim();"
    "function ok(){b.textContent='Copied';setTimeout(function(){b.textContent=l},2000)}"
    "if(navigator.clipboard){navigator.clipboard.writeText(t).then(ok,function(){})}"
    "else{var r=document.createRange();r.selectNodeContents(document.getElementById(b.getAttribute('data-copy')));"
    "var s=getSelection();s.removeAllRanges();s.addRange(r);document.execCommand('copy');ok()}})});"
)
COPY_JS_HASH = "sha256-" + base64.b64encode(hashlib.sha256(COPY_JS.encode()).digest()).decode()

CSP = (
    "default-src 'none'; style-src 'unsafe-inline'; script-src '" + COPY_JS_HASH + "'; "
    "img-src data:; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
)

HEADERS = {
    "Cache-Control": "private, no-store",
    "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Content-Security-Policy": CSP,
}

STYLE = """
:root{color-scheme:dark}
body{margin:0;background:#111418;color:#e8eaed;font:18px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
main{max-width:46rem;margin:0 auto;padding:1.2rem}
h1{font-size:1.7rem;margin:.4rem 0 1rem}
h2{font-size:1.25rem;margin:2rem 0 .6rem;color:#9ecbff}
a{color:#9ecbff}
.box{background:#1c2128;border-radius:12px;padding:1rem 1.2rem;margin:.8rem 0}
.link{font:700 1.6rem/1.3 ui-monospace,Menlo,Consolas,monospace;word-break:break-all;color:#fff;margin:.3rem 0 .8rem}
.qr{background:#fff;display:inline-block;padding:10px;border-radius:8px;line-height:0}
.qr svg{width:220px;height:220px}
button,.btn{font:inherit;background:#2f81f7;color:#fff;border:0;border-radius:8px;padding:.55rem 1.1rem;margin:.2rem .4rem .2rem 0;text-decoration:none;display:inline-block;cursor:pointer}
.btn.big{font-size:1.25rem;padding:.8rem 1.4rem}
button.quiet{background:#30363d}
button.danger{background:#b62324}
ol,ul{padding-left:1.3rem}
li{margin:.35rem 0}
small,.muted{color:#9aa4ae}
table{border-collapse:collapse;width:100%}
td,th{text-align:left;padding:.35rem .5rem;border-bottom:1px solid #30363d;font-size:.95rem}
code{background:#30363d;border-radius:4px;padding:0 .3rem}
"""


def _t(ts) -> str:
    if not ts:
        return "never"
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(int(ts)))


def qr_svg(text: str) -> str:
    return segno.make(text, error="m").svg_inline(scale=6, border=2, dark="#000", light="#fff", omitsize=False)


def dav_section(account: str, csrf: str, dav: dict) -> str:
    """WebDAV for TV players without Nuvio (Kodi, VLC, Nova Video Player):
    the films in the vault as folders, read-only, with the person's own
    user name and password."""
    e = html.escape
    url = dav["url"]
    host = url.split("://", 1)[1].split("/", 1)[0]
    out = [
        "<h2>Films in the vault on other TV apps (WebDAV)</h2><div class=box>",
        "<p>Players like <b>Kodi</b>, <b>VLC</b> or <b>Nova Video Player</b> can open the films Dave keeps in the vault "
        "as a network folder (WebDAV). Read-only: you can watch, not change anything.</p>",
    ]
    if dav.get("password"):
        out.append(
            "<p><b>Your WebDAV login. Write the password down now: it is shown only this once.</b></p>"
            f"<table><tr><td>Address</td><td><code id=davurl>{e(url)}</code></td></tr>"
            f"<tr><td>User name</td><td><code id=davuser>{e(account)}</code></td></tr>"
            f'<tr><td>Password</td><td><code id=davpw>{e(dav["password"])}</code> '
            "<button type=button data-copy=davpw>Copy</button></td></tr></table>"
        )
    elif dav.get("on"):
        out.append(
            f"<p>WebDAV is on for <b>{e(account)}</b> at <code>{e(url)}</code>. The password was shown once when you made it. "
            "Forgot it? Make a new one: the old one stops working.</p>"
        )
    else:
        out.append(f"<p>The address is <code>{e(url)}</code>. Make a password to switch it on.</p>")
    out.append(
        "<p><b>Kodi:</b> Videos, Files, Add videos..., Browse, Add network location. Protocol <b>WebDAV server (HTTPS)</b>, "
        f"server name <code>{e(host)}</code>, remote path <code>webdav</code>, port <code>443</code>, your user name and password. "
        "OK, then OK again to add it as a source.</p>"
        "<p><b>VLC</b> (Android TV): Browse, the plus (+) for a new favourite, protocol <b>WebDAVS</b>, "
        f"server <code>{e(host)}</code>, path <code>/webdav/</code>, then your user name and password.</p>"
        "<p><b>Nova Video Player:</b> Network, Add a share (or Network shares, +), type <b>WebDAV (HTTPS)</b>, "
        f"server <code>{e(host)}</code>, path <code>/webdav/</code>, port <code>443</code>, your user name and password.</p>"
        "<p class=muted>Each film is a folder; open it and pick the largest video file. Seeking works. "
        "A film that was never played may take a minute to start.</p>"
    )
    label = "Make a new password" if dav.get("on") or dav.get("password") else "Make a WebDAV password"
    out.append(
        f'<form method=post action="/setup/dav"><input type=hidden name=csrf value="{e(csrf)}">'
        f"<button type=submit name=action value=new>{label}</button>"
    )
    if dav.get("on") or dav.get("password"):
        out.append("<button class=quiet type=submit name=action value=off>Switch WebDAV off</button>")
    out.append("</form></div>")
    return "".join(out)


def render(cfg: dict, account: str, link: str | None, csrf: str, admin_rows: list | None, notice: str = "", dav: dict | None = None) -> str:
    e = html.escape
    wt = cfg.get("webtorUrl", "")
    rel = cfg.get("releases", {})
    links = cfg.get("links", [])
    parts = [
        "<!doctype html><html lang=en><head><meta charset=utf-8>",
        '<meta name=viewport content="width=device-width,initial-scale=1">',
        "<meta name=referrer content=no-referrer><meta name=robots content=noindex>",
        f"<title>Nuvio setup</title><style>{STYLE}</style></head><body><main>",
        f"<h1>Watch films and series on your TV and phone</h1>",
        f"<p>Hello {e(account)}. Nuvio is a free app for Android TV and Android phones. "
        "With the address below it finds films and series on Dave's server and plays them, "
        "with Thai and English subtitles. You set it up once. It takes about ten minutes.</p>",
    ]
    if notice:
        parts.append(f'<div class=box><b>{e(notice)}</b></div>')

    parts.append("<h2>1. Install Nuvio</h2><div class=box><p><b>Android TV</b> (Sony, TCL, Philips, Chromecast with Google TV, ...):</p><ol>"
                 "<li>On the TV, open the Play Store and install the app <b>Downloader</b> (by AFTVnews).</li>"
                 f"<li>Open Downloader, type <code>{e(rel.get('tvShort', ''))}</code> and press Go. Downloader downloads Nuvio (about 200 MB).</li>"
                 "<li>When the TV asks, allow Downloader to install apps. Then press Install.</li></ol>"
                 f'<p class=muted>The release page: <a rel="noreferrer noopener" href="{e(rel.get("tv", ""))}">{e(rel.get("tv", ""))}</a></p>'
                 "<p><b>Android phone:</b></p><ol>"
                 f'<li>On the phone, open <a rel="noreferrer noopener" href="{e(rel.get("mobile", ""))}">{e(rel.get("mobile", ""))}</a>.</li>'
                 "<li>Download the file that ends in <code>arm64-v8a-release.apk</code> and open it.</li>"
                 "<li>Allow the browser to install apps when the phone asks. Then press Install.</li></ol>"
                 "<p class=muted>Start Nuvio, choose <b>Continue without account</b>. On the TV choose <b>Essential</b>.</p></div>")

    parts.append("<h2>2. Add your address</h2>")
    if link:
        tap = "stremio://" + link.split("://", 1)[1] + "/manifest.json"
        parts.append(
            "<div class=box><p>This is your own address. You only type it once. Keep it to yourself: "
            "anyone with it can watch on Dave's server.</p>"
            f'<div class=link id=mylink>{e(link)}</div>'
            '<button type=button data-copy=mylink>Copy</button>'
            f'<a class=btn href="{e(tap)}">Open in Nuvio</a>'
            f'<p><span class=qr>{qr_svg(link)}</span></p>'
            "<p><b>On the TV:</b> Settings, then Content &amp; Discovery, then Addons. In the field <b>Install addon</b> "
            "type the address exactly as above, with <code>https://</code>, and press Install. "
            "Easier: on that screen choose <b>Manage from phone</b>, scan the TV's QR code with your phone, "
            "and paste your address there.</p>"
            "<p><b>On the phone:</b> press <b>Open in Nuvio</b> above. Or: Settings, then Content &amp; Discovery, "
            "then Addons, paste the address into <b>Addon URL</b> and press Install Addon.</p></div>"
        )
    else:
        parts.append("<div class=box><p>Your address is switched off. Ask Dave if you think this is a mistake.</p></div>")

    if link:
        parts.append(stremio_section(link))

    parts.append(
        "<h2>3. Settings that matter</h2><div class=box><ul>"
        "<li>Settings, Playback: <b>Subtitle language</b> Thai (or English). <b>Audio language</b> English.</li>"
        "<li>Leave <b>P2P streams</b> off. You do not need it.</li>"
        "<li>On the TV you may remove the add-ons <b>Cinemeta</b> and <b>OpenSubtitles</b>: your address already "
        "contains both, and without them no row shows up twice.</li></ul></div>"
    )
    parts.append(
        "<h2>4. Watching</h2><div class=box><ul>"
        "<li>Search for a film or series, or pick one from the rows on the home screen. "
        "The row <b>Webtor vault</b> holds the films Dave keeps on the server: they start fastest.</li>"
        "<li>Open it and pick a source. The ones at the top come from the vault, then the ones starting with <b>[WT]</b>. "
        "Higher numbers (2160p, 1080p) mean better picture.</li>"
        "<li>Subtitles: in the player choose <b>Thai (AI)</b>. It is translated while you watch: at first only the "
        "first minutes are there. If the subtitles stop, choose another track and then Thai (AI) again.</li>"
        f'<li>Dubbed audio: on <a rel="noreferrer noopener" href="{e(wt)}">{e(wt)}</a> open the film and press <b>Dub (AI)</b>. '
        "A few minutes later Nuvio shows a source like <b>Thai dub (AI)</b> for that film.</li></ul></div>"
    )
    parts.append(
        "<h2>5. If something does not work</h2><div class=box><ul>"
        "<li><b>No sources:</b> wait a few seconds and open the film again. Some titles have no source at all.</li>"
        "<li><b>Playback stays black or loads forever:</b> pick another source, preferably one from the vault or with more seeds.</li>"
        "<li><b>No Thai subtitles:</b> not every film has English subtitles to translate from. Try English.</li>"
        "<li><b>\"Failed to load\" when adding the address:</b> check every letter, and on the TV the <code>https://</code> in front.</li>"
        "<li><b>It worked before and now nothing loads:</b> your address may have been reset. Copy the address from this "
        "page again, add it in Nuvio and remove the old one. Still stuck? Tell Dave.</li></ul></div>"
    )
    if dav is not None:
        parts.append(dav_section(account, csrf, dav))
    if links:
        parts.append("<h2>Dave's other services</h2><div class=box><ul>")
        for l in links:
            parts.append(f'<li><a rel="noreferrer noopener" href="{e(l["url"])}">{e(l["name"])}</a>: {e(l["text"])}</li>')
        parts.append("</ul></div>")
    parts.append(
        "<h2>iPhone, iPad, Apple TV</h2><div class=box><p>Not tested. Nuvio has an iPhone version outside the "
        "App Store, but we have not tried it. There is no Apple TV app that we know of.</p></div>"
    )
    if link:
        parts.append(
            "<h2>Your address</h2><div class=box><p>If you shared your address by mistake, get a new one. "
            "The old one stops working at once, on every device: add the new one in Nuvio afterwards.</p>"
            f'<form method=post action="/setup/reset"><input type=hidden name=csrf value="{e(csrf)}">'
            "<button class=quiet type=submit>Get a new address</button></form></div>"
        )
    if admin_rows is not None:
        parts.append("<h2>Accounts (admin)</h2><div class=box><table><tr><th>Account</th><th>Created</th><th>Last used</th><th>WebDAV</th><th></th></tr>")
        for r in admin_rows:
            a = e(r["account"])
            if r.get("revoked"):
                state = f"revoked {_t(r['revoked'])}"
                btn = f'<button class=quiet name=action value=restore>Restore</button>'
            else:
                state = ""
                btn = f'<button class=danger name=action value=revoke>Revoke</button>'
            parts.append(
                f"<tr><td>{a} <small>{e(state)}</small></td><td>{_t(r.get('created'))}</td><td>{_t(r.get('last_used'))}</td>"
                f"<td>{'on, used ' + _t(r.get('dav_used')) if r.get('dav') else 'off'}</td>"
                f'<td><form method=post action="/setup/admin"><input type=hidden name=csrf value="{e(csrf)}">'
                f'<input type=hidden name=account value="{a}">{btn}</form></td></tr>'
            )
        parts.append("</table><p class=muted>Revoke stops that person's address and every film link made with it, "
                     "and their WebDAV login, at their next request. Restore gives them a new address (the old one stays dead) "
                     "and no WebDAV login until they make a new password.</p></div>")
    parts.append(f"<script>{COPY_JS}</script></main></body></html>")
    return "".join(parts)


def stremio_section(link: str) -> str:
    """For TVs without Android (Samsung, LG, Hisense VIDAA, ...) that run
    the standard Stremio app. Stremio needs the address WITH
    /manifest.json (it builds every other URL by replacing that ending),
    and a TV keeps its add-ons in the Stremio account: install once on
    another device signed in with the same account."""
    e = html.escape
    manifest = link + "/manifest.json"
    tap = "stremio://" + manifest.split("://", 1)[1]
    web = "https://web.stremio.com/#/addons?addon=" + quote(manifest, safe="")
    return (
        "<h2>Stremio (Samsung, LG, Hisense or any TV with Stremio)</h2><div class=box>"
        "<p>No Android on the TV, but it has the <b>Stremio</b> app? Your address works there too. "
        "For Stremio it ends in <code>/manifest.json</code>:</p>"
        f'<div class=link id=stremiolink>{e(manifest)}</div>'
        f'<a class="btn big" href="{e(tap)}">Install in Stremio</a>'
        '<button type=button data-copy=stremiolink>Copy address</button>'
        f'<a class=btn rel="noreferrer noopener" href="{e(web)}">Install on web.stremio.com</a>'
        "<ol>"
        "<li>On a computer or phone, open <b>web.stremio.com</b> (or the Stremio app) and sign in with the "
        "<b>same Stremio account</b> as on the TV.</li>"
        "<li>Press <b>Install in Stremio</b> (or <b>Install on web.stremio.com</b>) above. Or open Add-ons, "
        "paste the address into the add-on search box at the top, and press <b>Install</b>.</li>"
        "<li>On the TV, close Stremio and start it again. Add-ons travel with the account, so it is there now.</li>"
        "</ol>"
        "<p class=muted>Typing it on the TV itself also works: capital letters are fine, but keep "
        "<code>https://</code> in front and <code>/manifest.json</code> at the end. "
        "Thai (AI) subtitles and the <b>Webtor vault</b> rows show up in Stremio as in Nuvio. "
        "Dubbed audio (AI) needs a player that plays HLS: not tested on TVs. "
        "Stremio keeps your address in your Stremio account: if that account is shared, "
        "so is the address.</p></div>"
    )


def open_page(link: str) -> str:
    """What a browser sees at the short link itself (a scanned QR code)."""
    e = html.escape
    tap = "stremio://" + link.split("://", 1)[1] + "/manifest.json"
    return (
        "<!doctype html><html lang=en><head><meta charset=utf-8>"
        '<meta name=viewport content="width=device-width,initial-scale=1">'
        f"<meta name=referrer content=no-referrer><meta name=robots content=noindex><title>Nuvio</title><style>{STYLE}</style></head>"
        "<body><main><h1>Your Nuvio address</h1>"
        f'<div class=box><div class=link>{e(link)}</div><a class=btn href="{e(tap)}">Open in Nuvio</a>'
        "<p>Nuvio must be installed first. In Nuvio: Settings, Content &amp; Discovery, Addons: paste this address.</p>"
        f"<p>In Stremio, add <code>/manifest.json</code> at the end: <b>{e(link)}/manifest.json</b></p></div>"
        "</main></body></html>"
    )


OPEN_CSP = "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'"
