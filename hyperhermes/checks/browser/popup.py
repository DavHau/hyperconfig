"""A card payment in a cross-origin overlay that ends in a 3-D Secure popup, for the browser check
(default.nix): run as alice with hermes' own interpreter, through hermes' tool registry like the agent
loop, against her real camofox-browser and site.py's /checkout-3ds (the shape of a real hosted
payment: the processor's form in an iframe over the whole viewport).

  popup <shop> <processor>
    - browser_vault fills the TEST card into the processor's overlay frame;
    - a click on Pay inside that frame charges; the shop collapses the frame to 0x0 while its app
      keeps resetting the fields' inline style (the filled fields stay attached);
    - browser_vision still works after that (the hidden filled fields cannot be in the image), and
      its image carries no card value;
    - 6 s later the shop opens the bank's verification window without user activation: it opens
      (not blocked: the page reports popup-open), the next tool call follows it and says new_tab,
      browser_tabs lists both tabs;
    - Confirm in the window closes it; the task is back on the shop page, which shows the order
      confirmed.
    - browser_tabs switch/close work; another task sees none of these windows; a window.open loop
      leaves at most 3 windows.

Exits 1 on the first failed check; every check prints a PASS/FAIL line.
"""
import base64
import io
import json
import os
import subprocess
import sys
import time

home = os.environ["HERMES_HOME"]
os.makedirs(home, exist_ok=True)
with open(os.path.join(home, "config.yaml"), "w") as f:
    f.write("browser:\n  cloud_provider: camofox\n  command_timeout: 65\n  allow_private_urls: true\n"
            "plugins:\n  enabled: [camofox]\n"
            "agent:\n  disabled_toolsets: [browser-use, browser-cdp]\n")
os.makedirs(os.path.join(home, "plugins"), exist_ok=True)
if not os.path.lexists(os.path.join(home, "plugins", "camofox")):
    os.symlink(os.environ["CAMOFOX_PLUGIN"], os.path.join(home, "plugins", "camofox"))
    with open(os.environ["CAMOFOX_PLUGIN_RECORD"]) as src, \
            open(os.path.join(home, "plugins", ".install-metadata.json"), "w") as dst:
        dst.write('{"camofox": ' + src.read() + '}')
os.makedirs(os.environ["TERMINAL_CWD"], exist_ok=True)

import importlib  # noqa: E402
from unittest.mock import patch  # noqa: E402

import requests  # noqa: E402
from PIL import Image  # noqa: E402

import model_tools  # noqa: E402,F401  (discovers the plugins)

bc = importlib.import_module("hermes_plugins.camofox.camofox_client")
from agent.vault_store import get_vault_store  # noqa: E402
from tools import browser_vault_tool as vault_tool  # noqa: E402
from tools.registry import registry  # noqa: E402

TESSERACT = os.environ["TESSERACT"]
# A test card number (Stripe's), never a real one.
CARD = {"card_number": "4242424242424242", "cardholder_name": "Test User", "exp_month": "12", "exp_year": "2034",
        "cvc": "987", "billing_postal_code": "10115"}
SECRETS = ["4242424242424242", "4242 4242 4242 4242", "4242-4242-4242-4242", "12/34"]
T = "popup-a"


def check(cond, what):
    print(("PASS " if cond else "FAIL ") + what, flush=True)
    if not cond:
        sys.exit(1)


def call(name, **args):
    out = registry.dispatch(name, args, task_id=T)
    shown = out if isinstance(out, str) else json.dumps({k: v for k, v in out.items() if k != "content"})
    print(f"--- {name}({json.dumps(args)}) -> {shown[:700]}", flush=True)
    check(not any(s in shown for s in SECRETS), f"{name} carries no card value")
    return out


def call_json(name, **args):
    return json.loads(call(name, **args))


def events(origin):
    return requests.get(origin + "/events", timeout=10).json()


def wait_event(origin, name, seconds):
    deadline, seen = time.monotonic() + seconds, []
    while time.monotonic() < deadline:
        seen += [e["event"] for e in events(origin)]
        if name in seen:
            return seen
        time.sleep(0.5)
    return seen


def ref_of(snapshot, needle):
    return next((line.split("[", 1)[1].split("]", 1)[0] for line in snapshot.split("\n")
                 if needle in line and "[e" in line), None)


def ocr_digits(raw):
    buf = io.BytesIO()
    Image.open(io.BytesIO(raw)).convert("RGB").save(buf, "PNG")
    text = subprocess.run([TESSERACT, "stdin", "stdout", "--psm", "11"], input=buf.getvalue(),
                          capture_output=True, check=True).stdout.decode(errors="replace")
    return text, "".join(ch for ch in text if ch.isdigit())


def popup(shop, processor):
    meta = get_vault_store().add_item("payment", "test card", CARD, origin=shop)
    events(processor), events(shop)
    check(call_json("browser_navigate", url=shop + "/checkout-3ds").get("success") is True, "the shop checkout loads")
    deadline = time.monotonic() + 20
    snap = ""
    while time.monotonic() < deadline and "Pay 1,000.00" not in snap:
        snap = call_json("browser_snapshot")["snapshot"]
        time.sleep(0.5)
    check("Pay 1,000.00" in snap, "the processor's overlay frame is in the snapshot")

    # Earlier windows of the task (product pages opened in new tabs) stay open: they must not cost the
    # payment its window later.
    opened_at = time.monotonic()
    call_json("browser_console", expression="(() => { for (const p of ['/self-close?no', '/bank-3ds?a', '/bank-3ds?b']) "
              "window.open(p.replace('/self-close?no', '/bank-3ds?c')); return 1; })()")
    call_json("browser_tabs", action="switch", tab="0")
    check(len(call_json("browser_tabs").get("tabs", [])) == 4, "three windows of the task stay open")

    with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
            patch("approval.prompt.request_elicitation_consent", return_value="accept"):
        out = call_json("browser_vault", action="fill", handle=meta.id)
    check(out.get("success") is True and out.get("frames") == [processor], "the vault fills the card into the overlay frame")

    with patch("tools.vision_tools._should_use_native_vision_fast_path", return_value=True):
        before = call("browser_vision", question="Is the card form filled?")
    check(not isinstance(before, str), "browser_vision works on the filled form (masked)")

    while time.monotonic() - opened_at < 10.5:  # (a page's window burst budget is 3 per 10 s)
        time.sleep(0.5)
    call_json("browser_console", expression="(() => { window.open('/bank-3ds?d'); return 1; })()")
    call_json("browser_tabs", action="switch", tab="0")
    check(len(call_json("browser_tabs").get("tabs", [])) == 5, "four windows of the task are open (the most it keeps)")
    pay = ref_of(call_json("browser_snapshot")["snapshot"], "Pay 1,000.00")
    check(pay is not None, "Pay has a ref")
    check(call_json("browser_click", ref="@" + pay).get("success") is True, "Pay is clicked")
    check("charged-card" in wait_event(processor, "charged-card", 10), "the processor charged the filled card")

    # The overlay is collapsed and its app keeps resetting the fields' style: the screenshot is sent.
    time.sleep(1)
    with patch("tools.vision_tools._should_use_native_vision_fast_path", return_value=True):
        out = call("browser_vision", question="What does the checkout say?")
    check(not isinstance(out, str), "browser_vision works after Pay, with the filled frame collapsed "
          f"(was capture_refused): {out if isinstance(out, str) else ''}")
    with open(out["meta"]["screenshot_path"], "rb") as f:
        text, digits = ocr_digits(f.read())
    print("OCR after Pay:", " ".join(text.split())[:200], flush=True)
    check("4242424242424242" not in digits and "Processing" in text, "the image shows the shop's page, no card value")

    # The bank's window opens without user activation; the next call follows it.
    check("popup-open" in wait_event(shop, "popup-open", 15), "the page's window opened (no popup blocker)")
    time.sleep(1)  # (it loads its page; a window still blank is not followed yet)
    time.sleep(1)
    # The next call is a click on the shop page the model last saw: it still lands there, and its
    # result reports the window; the task then continues in the window.
    out = call_json("browser_click", text="Need help")
    check(out.get("success") is True and out.get("new_tab", {}).get("url", "").endswith("/bank-3ds"),
          "a click with the window just opened acts on the shop page and reports new_tab")
    check("help" in wait_event(shop, "help", 10), "the click reached the shop page")
    out = call_json("browser_snapshot")
    check("Bank verification" in out.get("snapshot", ""), "the next read shows the window")
    tabs = call_json("browser_tabs")
    check(len(tabs.get("tabs", [])) == 5 and tabs["tabs"][-1]["opened_by_page"] and tabs["tabs"][-1]["current"]
          and not tabs["tabs"][0]["opened_by_page"],
          "browser_tabs lists the shop and its windows, the bank's current (the oldest window made room)")

    # A ref of the shop page is not sent to the window: switch back and forth explicitly.
    sw = call_json("browser_tabs", action="switch", tab="0")
    check(sw.get("success") is True and "/checkout-3ds" in sw["switched_to"]["url"], "switch to the shop tab")
    check(call_json("browser_tabs", action="switch", tab="4").get("success") is True, "and back to the window")

    confirm = ref_of(call_json("browser_snapshot")["snapshot"], "Confirm payment")
    check(confirm is not None, "the window's Confirm has a ref")
    out = call_json("browser_click", ref="@" + confirm)
    check(out.get("success") is True and out.get("window_closed") is True and "/checkout-3ds" in out["back_to_tab"]["url"],
          "the click that closed its own window succeeds and says the task is back on the shop")
    check("3ds-ok" in wait_event(processor, "3ds-ok", 10), "the bank received the confirmation")
    deadline = time.monotonic() + 15
    out = {}
    while time.monotonic() < deadline:
        out = call_json("browser_snapshot")
        if "Order confirmed" in out.get("snapshot", ""):
            break
        time.sleep(0.5)
    check("Order confirmed" in out.get("snapshot", ""), "the window closed itself and the task is back on the shop, "
          "which shows the order confirmed")
    tabs = call_json("browser_tabs")
    check(len(tabs.get("tabs", [])) == 4 and tabs["tabs"][0]["current"], "the closed window left the tab list")
    for _ in range(3):
        call_json("browser_tabs", action="close", tab="1")
    check(len(call_json("browser_tabs").get("tabs", [])) == 1, "the other windows are closed")

    # A window that closes itself between two calls: the next call is back on the opener.
    call_json("browser_console", expression="(() => { window.open('/self-close'); return 1; })()")
    deadline, out = time.monotonic() + 15, {}
    while time.monotonic() < deadline and "back_to_tab" not in out:
        out = call_json("browser_snapshot")
        time.sleep(0.5)
    check("back_to_tab" in out and "Order confirmed" in out.get("snapshot", ""),
          "a window that closed itself between calls: the next call says back_to_tab and shows the shop")

    # A target=_blank link: followed too; close it, back on the opener.
    call_json("browser_console", expression="(() => { const a = document.createElement('a'); a.href = '/bank-3ds'; "
              "a.target = '_blank'; a.id = 'blank'; a.textContent = 'Terms (new tab)'; document.body.appendChild(a); return 1; })()")
    out = call_json("browser_click", text="Terms (new tab)")
    check(out.get("new_tab", {}).get("url", "").endswith("/bank-3ds"), "a target=_blank click reports and follows the new tab")
    out = call_json("browser_tabs", action="close", tab="1")
    check(out.get("success") is True and len(call_json("browser_tabs")["tabs"]) == 1, "browser_tabs close closes it")
    check("Order confirmed" in call_json("browser_snapshot").get("snapshot", ""), "the task is on the shop again")

    # Another task of the same agent sees none of this task's windows.
    time.sleep(10.5)  # (the windows above used up the burst budget, 3 per 10 s, on a fast run)
    call_json("browser_console", expression="(() => { window.open('/bank-3ds', 'w2'); return 1; })()")
    mine = call_json("browser_tabs")
    other = json.loads(registry.dispatch("browser_navigate", {"url": shop + "/checkout-3ds"}, task_id="popup-b"))
    theirs = json.loads(registry.dispatch("browser_tabs", {}, task_id="popup-b"))
    print("task A tabs:", mine, "task B tabs:", theirs, flush=True)
    check(other.get("success") is True and len(theirs.get("tabs", [])) == 1 and "/checkout-3ds" in theirs["tabs"][0]["url"],
          "another task lists only its own tab, not this task's windows")

    # A page that opens windows in a loop gets a few, not one per call; the task's tab still works.
    call_json("browser_tabs", action="switch", tab="0")
    loop = call_json("browser_console", expression="(() => { for (let i = 0; i < 30; i++) window.open('/bank-3ds?' + i, 'w' + i); return 1; })()")
    time.sleep(1)
    n = len(call_json("browser_tabs").get("tabs", []))
    check(2 <= n <= 5, f"a window.open loop is refused past the burst budget ({n} tabs)")
    check("windows_refused" in loop or "windows_refused" in json.dumps(call_json("browser_tabs")),
          "the refused windows are reported")
    check("Order confirmed" in call_json("browser_tabs", action="switch", tab="0").get("switched_to", {}).get("title", "")
          or "Order confirmed" in call_json("browser_snapshot").get("snapshot", ""), "the shop tab still works")

    for task in (T, "popup-b"):
        requests.delete(f"{bc.get_camofox_url()}/sessions/{bc.get_session(task)['user_id']}",
                        headers=bc._auth_headers(), timeout=30)


if __name__ == "__main__":
    popup(sys.argv[2], sys.argv[3])
    print("ALL PASSED", flush=True)
