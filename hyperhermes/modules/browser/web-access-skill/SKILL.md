---
name: web-access
description: Find, read and download things on the web from this host. Use whenever a task fetches or reads a web page or file, or a site answers 403, Cloudflare "Just a moment...", a CAPTCHA, a region block or another bot wall (the residential proxy is part of it). Read before reaching for curl or blocked-page-recovery.
---

# Web access on this host

Three tools, in this order. Do not skip ahead, and do not fall back to the
terminal for web pages.

1. `web_search` (SearXNG on this host) to find pages. Never fetch a search
   engine's result page (DuckDuckGo, Bing, Google, Brave, Startpage) with
   `web_extract` or the browser instead: they rate-limit and block that.
2. `web_extract` (up to 5 URLs per call; also `hermes_tools.web_extract`
   in `execute_code`) to read a page. It fetches with Chrome's TLS
   fingerprint, keeps the main text, reads PDFs, and when the page is
   blocked or needs JavaScript it renders it once more in a headless
   anti-detect Firefox (Camoufox) by itself. When this host's IP is
   blocked, it retries through the residential proxy by itself (see
   below) and says so at the top of the content. Its error says why a page
   failed and what to do next; do that (see Diagnose).
3. `browser_navigate` and the other `browser_*` tools (a Camofox server:
   anti-detect Firefox) when `web_extract` reports the page blocked, and
   for interactive pages, forms and logins. A navigation waits up to ~30 s
   for a Cloudflare or Turnstile interstitial to clear and ticks its
   checkbox, and retries once by itself when the browser was starting
   cold. Cookies persist per agent, so a check cleared once carries
   over. Subagents and scheduled jobs browse in a context of their own
   (no saved logins, nothing shared with parallel tasks);
   `browser_context` with `shared` joins the agent's saved logins when a
   task needs one. `browser_snapshot` returns the page's elements with
   refs (those inside iframes too); on a big page pass `scope` (e.g.
   `iframe` or a form's name) or `diff=true` (only what changed since your
   last snapshot) instead of re-reading it whole. `browser_vision` shows a
   screenshot; `browser_click` with `x` and `y` clicks a point of it when
   no ref reaches the control; `browser_console` with `expression`
   evaluates JavaScript in the page.
   Fields the vault filled show as `••••` in snapshots and as grey boxes in
   screenshots; if the browser refuses a screenshot (`capture_refused`),
   use `browser_snapshot` and carry on.

A `g-recaptcha` class or a reCAPTCHA badge in the page source is no
reason to give up. Most such buttons carry an invisible reCAPTCHA that
passes without a challenge when clicked in the browser: click through
(close any ad tab it opens) and see what happens first.

When an image CAPTCHA blocks the page (a reCAPTCHA checkbox or image
grid, hCaptcha, GeeTest, a slider or distorted text), call
`browser_solve_captcha`: the browser ticks the box and solves the
challenge itself (up to 2 min), also inside nested frames (a payment
form's hCaptcha). On `solved`, submit the page's form. Otherwise follow
its `next` field: a check that drew no widget means this host's IP is
distrusted (use the residential proxy, below); a second `failed` means
report the CAPTCHA as the blocker. Do not click grid tiles yourself.

## Blocked sites: the residential proxy

Where this host has one (`browser_navigate` then takes a `country`, and
`RESIDENTIAL_PROXY_URL` is set), a paid residential proxy sends requests
from a real home connection in the country you pick instead of this
host's datacenter address. Sites that block datacenter addresses usually
let it through. Using it is your job, not the user's: never stop at "the
site blocked me" or ask the user whether to try it.

- `web_extract` uses it by itself on a block (exit country from the
  site's country domain, e.g. `.co.th` -> TH, else the default), and
  `country="XX"` forces it, e.g. to see a site as a visitor from that
  country or to retry a block from another country.
- The browser switches by itself only in a context of its own (a
  subagent, a scheduled job) when a page stays a block page or the site
  does not answer this host; the result says so. Otherwise the result has
  a `next` field (a block page also `blocked`): do what it says, usually
  `browser_navigate(url, country="XX")`. The task's browser then stays on
  that exit (one IP, its own cookies, none of the saved logins) until
  `browser_navigate(url, country="off")`.
- Terminal, only for APIs and files: `curl -x "$RESIDENTIAL_PROXY_URL"
  -U <cc>-session-<id>: <url>` (`<cc>` the country, e.g. `sg`; `<id>` 6-10
  letters/digits picked once per task keeps one exit IP for ~30 min).
  Never with a spoofed browser User-Agent.
- A site that does not answer this host at all (no connection, or the TLS
  handshake hangs): `web_extract` goes through the proxy by itself after
  10 s. In the terminal use `curl --connect-timeout 10` and never `--retry`
  after a connect timeout; fetch small files through the proxy with the
  site's country as user name (`-x "$RESIDENTIAL_PROXY_URL" -U th:`).

It costs real money per gigabyte, shared by every agent on this host: a
text page is a fraction of a cent, media and large files are what drain
it. So never stream video or download large files, images or media
through it, and never use it for search-result pages. Never log in to the
owner's own accounts (mail, bank, shops, social media) through it unless
they asked: a login from a foreign home IP can lock the account.

- The proxy's traffic is used up ("used up", "out of paid traffic", HTTP
  402 from the proxy): do not retry and do not try other countries; go on
  without it and tell the user the residential proxy is out of traffic.
- The proxy could not reach the site or open it via that country: try one
  other country, then report the site as blocked. Not when `web_extract`
  says both routes failed: then use another source.
- Still blocked through the proxy: the site blocks more than the IP
  (fingerprint, account). Report it; do not loop.

`web_search` needs nothing from you: SearXNG's engines that this host's
own exit cannot reach go through the proxy on their own.

## When web_search results look irrelevant

Search engines sometimes answer with junk: pages that have nothing to do
with the query (unrelated shops, forums, login pages). Do not build an
answer on them. Instead:

1. Tell the user in one line that the search returned unrelated results
   (with no user in the loop, note it in your result).
2. Rephrase the query once: fewer words, the key names, no quotes or
   numbers that may not appear on the page.
3. Still junk: go to the site directly. Guess the obvious URL (the
   operator's, vendor's or project's own site, e.g. `https://dialog.lk`
   for Dialog Sri Lanka) and read it with `web_extract`; if that is
   blocked, the browser (with the residential proxy where this host has
   it).

Nothing else: no loop of further rephrasings, no reports or tickets about
the search engine.

## Downloads

The browser keeps every file a click starts: a download link or button,
a form that answers with a file, a script. After the click, call
`browser_downloads` without arguments: it lists the session's downloads
(id, filename, size, status) and waits up to 15 s for a new one; call it
again while a slow one runs. Then `browser_downloads` with
`save="<id>"` (or `save="latest"`) writes the file into the working
directory and returns its path, size and sha256 (`path` picks a name or
subdirectory inside it, `overwrite=true` replaces a file). Over 50 MB it
refuses; fetch the listed URL with curl.

A file URL you can read (an `href`) is fine with `curl -fL -o <file>
<url>`. `web_extract` refuses files over 25 MB and binaries. A scanned
PDF that `web_extract` reports without a text layer: download it with
curl and `read_file` it (OCR runs there; the `ocr` skill for page ranges).

If `browser_downloads` fails or never lists the file, hand the CAPTCHA
token to curl: stop the form's submit (set its `action` to
`javascript:void(0)`), click so the browser passes the CAPTCHA, read the
form fields including `g-recaptcha-response` and `document.cookie` with
`browser_console`, then re-POST with `curl -L -b '<cookies>' -d
'<fields>' <form URL>`. A needed HttpOnly cookie is missing from
`document.cookie`; then this fails, so report that. Do not re-POST with
`fetch()` in the page: a redirect to another host fails there with
"NetworkError".

## Never

- Never run `curl`/`wget` with a spoofed User-Agent or browser headers
  against a Cloudflare or WAF protected site: they block on the TLS
  fingerprint, not the headers. curl is fine for APIs, raw text files and
  direct file URLs.
- Never retry a failing URL in a loop.

## Diagnose before calling a page blocked

- DNS lookup failed / unknown host / NXDOMAIN: the domain does not exist.
  Confirm with `getent hosts <domain>` (no output = gone). Say the site no
  longer exists; do not report it as blocked and do not guess hostnames.
- 404 / 410: the page is gone or the URL is wrong; search for it.
- 429: rate limit. Back off and move on; never hammer the host again in a
  loop, web.archive.org (Wayback, CDX) included.
- The site's own 403 page in the real browser ("flagged as suspicious",
  "access denied") after the challenge wait: an IP or reputation block of
  this host. More tries from this host will not pass it: switch to the
  residential proxy (above) where this host has one; report it only when
  that is blocked too, or the host has none.

## Archives come last

For a live page the order is `web_extract`, then the browser (with the
residential proxy where there is one). Only when those fail, or the page
is gone, use the `blocked-page-recovery` skill for archived copies
(Wayback, archive.today). Its ladder lists the real browser last; here
you have already tried it, so skip that step.
