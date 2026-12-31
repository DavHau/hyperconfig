"""browser_navigate's residential proxy for the browser check (default.nix), run as alice with
hermes' own interpreter, through hermes' tool registry, against her real camofox-browser and a
stand-in residential proxy (residential-stub.py) that answers every page through it with
"via residential <proxy username>" and serves /blocked* directly as a Cloudflare-style block page.
Managed persistence is on, as on every agent: the top-level session browses in the agent's shared
profile, a delegate_task child in a context of its own.

  residential <site> <cctld-site>
      - browser_residential is gone; browser_navigate offers `country`;
      - by default the browser goes direct; country=us loads through the proxy as `us`, an omitted
        country stays there, 'off' goes direct again; a bad country is refused;
      - the shared profile on a block page does not switch: `blocked` and `next` (the country call);
      - a child on a block page switches by itself, once per host: the ccTLD's country (.co.th ->
        th) or the default (sg), and the page loads through the proxy; only that host: another
        host goes back to the direct context;
      - HERMES_RESIDENTIAL_AUTO=0: a child does not switch either.
  silent <mute-host:port> <full-host:port> <site>
      sites that do not answer this host (.co.th; the first never answers the TLS hello, the
      second takes no connection):
      - the shared profile gets `next` with country=TH, in a new tab and in an open one, which
        keeps its page however many sites are silent;
      - a child switches to TH by itself, and the page loads through the proxy;
      - a site that connects and is slow (plain http on the first) is a timeout: no switch, no next.

Exits 1 on the first failed check; every check prints a PASS/FAIL line.
"""
import importlib
import json
import os
import sys

home = os.environ["HERMES_HOME"]
os.makedirs(home, exist_ok=True)
with open(os.path.join(home, "config.yaml"), "w") as f:
    f.write("browser:\n  cloud_provider: camofox\n  command_timeout: 65\n  allow_private_urls: true\n"
            "  camofox:\n    managed_persistence: true\n"
            "plugins:\n  enabled: [camofox]\n"
            "agent:\n  disabled_toolsets: [browser-use, browser-cdp]\n")
os.makedirs(os.path.join(home, "plugins"), exist_ok=True)
if not os.path.lexists(os.path.join(home, "plugins", "camofox")):
    os.symlink(os.environ["CAMOFOX_PLUGIN"], os.path.join(home, "plugins", "camofox"))
    with open(os.environ["CAMOFOX_PLUGIN_RECORD"]) as src, \
            open(os.path.join(home, "plugins", ".install-metadata.json"), "w") as dst:
        dst.write('{"camofox": ' + src.read() + '}')
os.makedirs(os.environ["TERMINAL_CWD"], exist_ok=True)

import model_tools  # noqa: E402  (discovers the plugins)
from agent.delegation_context import delegated_child_context  # noqa: E402
from hermes_cli.config import load_config  # noqa: E402
from hermes_cli.tools_config import _get_platform_tools  # noqa: E402
from tools.registry import registry  # noqa: E402


def check(cond, what):
    print(("PASS " if cond else "FAIL ") + what, flush=True)
    if not cond:
        sys.exit(1)


def call(task, name, **args):
    out = registry.dispatch(name, args, task_id=task)
    print(f"--- {name}({json.dumps(args)}) [{task}] -> {out[:600]}", flush=True)
    return json.loads(out)


def body(task):
    return call(task, "browser_console", expression="document.body.textContent").get("result") or ""


def residential(site, cc_site):
    cfg = load_config()
    defs = model_tools.get_tool_definitions(
        enabled_toolsets=sorted(_get_platform_tools(cfg, "cli")),
        disabled_toolsets=cfg["agent"]["disabled_toolsets"], quiet_mode=True,
        skip_tool_search_assembly=True)
    names = {t["function"]["name"]: t["function"] for t in defs}
    check("browser_residential" not in names, "browser_residential is no longer offered")
    check("country" in names["browser_navigate"]["parameters"]["properties"],
          "browser_navigate offers country with RESIDENTIAL_PROXY_URL set")

    T = "res-top"
    r = call(T, "browser_navigate", url=site + "/plain")
    check(r.get("success") is True and r.get("egress") == "direct", "a page loads directly (egress direct)")
    check("via residential" not in body(T), "by default the browser does not use the proxy")

    r = call(T, "browser_navigate", url=site + "/plain", country="us")
    check(r.get("success") is True and r.get("egress") == "residential US", "country=us: egress residential US")
    check("via residential us" in body(T), "the page came through the proxy with country us")
    r = call(T, "browser_navigate", url=site + "/plain-2")
    check(r.get("egress") == "residential US" and "via residential us" in body(T), "an omitted country stays on it")

    check(call(T, "browser_navigate", url=site + "/plain", country="usa").get("success") is False,
          "a bad country is refused")

    r = call(T, "browser_navigate", url=site + "/plain", country="off")
    check(r.get("success") is True and r.get("egress") == "direct", "country=off: egress direct")
    check("via residential" not in body(T), "after 'off' the browser is direct again")

    # The shared profile (saved logins): never switched by itself.
    r = call(T, "browser_navigate", url=cc_site + "/blocked-top")
    check(r.get("egress") == "direct" and "Attention Required" in (r.get("blocked") or ""),
          "the shared profile on a block page: blocked, no switch")
    check('country="TH"' in (r.get("next") or ""), "next names browser_navigate(country=TH) for a .co.th site")

    # A child's own context switches by itself.
    with delegated_child_context("child-session-res"):
        C = "res-child"
        r = call(C, "browser_navigate", url=cc_site + "/blocked-child")
        check(r.get("egress") == "residential TH" and "blocked" not in r, "a child switches to TH by itself")
        check("by itself" in (r.get("note") or ""), "the result's note says so")
        check("via residential th-session-" in body(C), "the page came through the proxy as th")

        C2 = "res-child-2"
        r = call(C2, "browser_navigate", url=site + "/blocked-a")
        check(r.get("egress") == "residential SG" and "via residential sg" in body(C2),
              "a site without a country TLD switches to the default country SG")
        r = call(C2, "browser_navigate", url=cc_site + "/plain")
        check(r.get("egress") == "direct" and "via residential" not in body(C2),
              "per host: another host goes back to the direct context")
        r = call(C2, "browser_navigate", url=site + "/plain")
        check(r.get("egress") == "residential SG" and "via residential sg" in body(C2),
              "per host: the switched host loads through the proxy again")
        call(C2, "browser_navigate", url=site + "/plain", country="off")
        r = call(C2, "browser_navigate", url=site + "/blocked-b")
        check(r.get("egress") == "direct" and r.get("blocked"), "once per host: no second switch, blocked instead")

        os.environ["HERMES_RESIDENTIAL_AUTO"] = "0"
        try:
            r = call("res-child-3", "browser_navigate", url=site + "/blocked-c")
            check(r.get("egress") == "direct" and r.get("blocked") and r.get("next"),
                  "HERMES_RESIDENTIAL_AUTO=0: no switch, blocked + next")
        finally:
            os.environ.pop("HERMES_RESIDENTIAL_AUTO")
    # Task end: the children's contexts (direct and residential) go, as after a real subagent.
    tools = importlib.import_module("hermes_plugins.camofox.camofox_tools")
    for task in ("res-child", "res-child-2", "res-child-3"):
        tools.cleanup_task(task)
    registry.dispatch("browser_navigate", {"url": site + "/end", "country": "off"}, task_id=T)


def silent(mute, full, site):
    T = "silent-open"
    check(call(T, "browser_navigate", url=site + "/plain").get("success") is True, "a tab with a page")
    for task, url in (("silent-new", f"https://{mute}/"), (T, f"https://{mute}/"), (T, f"http://{full}/"),
                      (T, f"https://{mute}/again")):
        r = call(task, "browser_navigate", url=url)
        check(r.get("success") is False and "(no_answer)" in r["error"], f"{url}: the error says the site did not answer")
        check(r.get("egress") == "direct" and 'country="TH"' in (r.get("next") or ""),
              "the shared profile stays direct; next names country=TH")
    check("page /plain" in body(T), "the open tab still has its page")
    with delegated_child_context("child-session-silent"):
        C = "silent-child"
        r = call(C, "browser_navigate", url=f"http://{full}/page")
        check(r.get("success") is True and r.get("egress") == "residential TH",
              "no connection: a child switches to TH by itself")
        check("no answer from the site" in r.get("note", ""), "the note says why")
        check("via residential th-session-" in body(C), "the page came through the proxy as th")
        r = call("silent-child-2", "browser_navigate", url=f"https://{mute}/")
        check("tried the residential proxy by itself (exit TH)" in r.get("note", ""),
              "no TLS answer: a child tries the proxy as TH by itself (the stand-in refuses https)")
        r = call("silent-child-3", "browser_navigate", url=f"http://{mute}/slow")
        check(r.get("success") is False and r.get("egress") == "direct" and "note" not in r and "next" not in r
              and "no_answer" not in r["error"], "connected but slow: no switch, no next")
    tools = importlib.import_module("hermes_plugins.camofox.camofox_tools")
    for task in ("silent-child", "silent-child-2", "silent-child-3"):
        tools.cleanup_task(task)


if __name__ == "__main__":
    {"residential": residential, "silent": silent}[sys.argv[1]](*sys.argv[2:])
    print("ALL PASSED", flush=True)
