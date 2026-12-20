// The private ports' way out of "signed in with the wrong account"
// (./default.nix, "Wrong account"): nginx's 403 server renders a page with
// one button, the button posts to /.hermes-serve-login/switch on the port's
// own host, which drops this host's login cookie and sends the browser to
// /.hermes-serve-login/reselect, a fresh sign-in with the issuer's account
// choice (prompt=select_account), back to the page asked for.
//
// Return target: a path on the same host only, never a URL. Anything that
// is not "/" followed by printable ASCII, starts with "//" or "/\" (which
// browsers read as another host), or points into the login's own prefix
// becomes "/". oauth2-proxy checks the target once more at /start.

var PREFIX = "/.hermes-serve-login";

// A return path on this host, or "/". The login's own paths are refused
// as written, once more decoded, and in upper case; a dot-segment spelling
// may still reach them, which costs at most a sign-out of this host (a
// plain link to its sign_out does the same).
function samePath(p) {
  if (typeof p !== "string" || !/^\/(?![\/\\])[\x21-\x7e]*$/.test(p)) {
    return "/";
  }
  var plain;
  try {
    plain = decodeURIComponent(p);
  } catch (e) {
    return "/";
  }
  if (plain.toLowerCase().indexOf(PREFIX) === 0 || p.toLowerCase().indexOf(PREFIX) === 0) {
    return "/";
  }
  return p;
}

// The rd query argument, percent-decoded once, then checked.
function rdArg(r) {
  try {
    return samePath(decodeURIComponent(r.variables.arg_rd || ""));
  } catch (e) {
    return "/";
  }
}

function html(s) {
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

// The same page whether the port serves anything or not, and for every
// account: nothing on it names the host, the port, an app or the account.
// Only the visitor's own request path rides along, in the form's action.
function forbidden(r) {
  var target = samePath(r.variables.request_uri);
  var action = PREFIX + "/switch?rd=" + encodeURIComponent(target);
  var page =
    '<!doctype html>\n<html lang="en"><head><meta charset="utf-8">' +
    '<meta name="viewport" content="width=device-width, initial-scale=1">' +
    '<meta name="color-scheme" content="dark light">' +
    "<title>Not published</title><style>" +
    ":root{color-scheme:dark;--bg:#111418;--fg:#e6e8eb;--mute:#9aa3ad;--btn:#3b82f6;--btnfg:#fff}" +
    "@media (prefers-color-scheme: light){:root{color-scheme:light;--bg:#f6f7f9;--fg:#15181c;--mute:#5b6470;--btn:#2563eb}}" +
    "body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;" +
    "background:var(--bg);color:var(--fg);font:16px/1.5 system-ui,sans-serif}" +
    "main{max-width:26rem;padding:2rem 1.5rem;text-align:center}" +
    "p{margin:0 0 1.5rem}.hint{color:var(--mute);font-size:.9rem;margin-top:1.25rem}" +
    "button{font:inherit;font-weight:600;width:100%;padding:.9rem 1rem;border:0;border-radius:.6rem;" +
    "background:var(--btn);color:var(--btnfg);cursor:pointer}" +
    "</style></head><body><main>" +
    "<p>Not published, or not published for this account.</p>" +
    '<form method="post" action="' + html(action) + '">' +
    '<button type="submit">Sign in with another passkey</button></form>' +
    '<p class="hint">On the sign-in page, choose \u201cUse a different account\u201d.</p>' +
    "</main></body></html>\n";
  r.headersOut["Content-Type"] = "text/html; charset=utf-8";
  r.headersOut["Cache-Control"] = "no-store";
  r.headersOut["X-Content-Type-Options"] = "nosniff";
  // No form-action: browsers apply it to the redirects after the post too,
  // and those end at the issuer.
  r.headersOut["Content-Security-Policy"] =
    "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'";
  r.headersOut["Referrer-Policy"] = "same-origin";
  r.return(403, page);
}

// POST from this host's own page only: the Origin must be the port host's
// own (another agent's page or a public port is same-site but another
// origin; the Fetch Metadata gate refuses cross-site posts before this
// runs). Drops the login cookie (and oauth2-proxy's split parts of it),
// then 303 to the fresh sign-in.
function switchAccount(r) {
  if (r.method !== "POST") {
    r.headersOut["Allow"] = "POST";
    r.return(405, "Method not allowed.\n");
    return;
  }
  if (r.headersIn["Origin"] !== r.variables.hermes_serve_self_origin) {
    r.return(403, "Refused: a request from another site.\n");
    return;
  }
  var name = r.variables.hermes_serve_cookie_name;
  var attrs = "=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax" + (name.indexOf("__Host-") === 0 ? "; Secure" : "");
  var names = [name];
  (r.headersIn["Cookie"] || "").split(";").forEach(function (pair) {
    var n = pair.trim().split("=")[0];
    if (n.indexOf(name + "_") === 0 && /^[0-9]+$/.test(n.slice(name.length + 1)) && names.indexOf(n) < 0) {
      names.push(n);
    }
  });
  r.headersOut["Set-Cookie"] = names.map(function (n) {
    return n + attrs;
  });
  r.headersOut["Cache-Control"] = "no-store";
  r.return(303, PREFIX + "/reselect?rd=" + encodeURIComponent(rdArg(r)));
}

// js_set for /reselect: the return path, cleaned again (the browser may
// call it directly), percent-encoded for oauth2-proxy's rd parameter.
function reselectTarget(r) {
  return encodeURIComponent(rdArg(r));
}

export default { forbidden, switchAccount, reselectTarget };
