"""Vault driver for the browser check (default.nix; hermes' vault on the camofox plugin's page backend
and patches/hermes-vault-generate-password.patch), run as alice with hermes' own interpreter, through hermes' tool
registry like the agent loop, against her real camofox-browser and the login and signup pages of site.py.

  vault <site>   the vault tools read the page's origin and fill a saved password into the page's
                 password field; on another origin the fill refuses and writes nothing. create_login
                 generates a password, saves it for the signup page's origin and fills the password
                 and its confirmation, never returning it; on a page without a password field it
                 saves nothing.

  card <site> <processor>
                 hosted card-field fill (hermes-vault-payment-iframe-*.patch, the plugin's
                 vault-frames.patch, camofox-browser's vault-frames plugin): a TEST card saved for the
                 shop's origin is filled into the card frame the checkout embeds directly from the
                 processor origin (made a known processor here; the real list holds Stripe, Adyen,
                 Braintree, Square); the same frame served from another origin is named as an unknown
                 processor in the consent (declined here: nothing written), and the processor frame
                 nested inside such a frame is never reached. Consent is answered yes by a
                 stand-in (headless has no prompt) and counted: a refused checkout never asks.

  hostile <site> <processor>
                 the vault's scripts never run where page code can reach them (Camoufox evaluates in an
                 Xray sandbox; the vault-frames plugin asserts it): on a login page and in a processor
                 card frame whose code hooks every built-in a fill script could call and walks fn.caller
                 from each hook (site.py /login-hostile, /checkout-hostile), the fill succeeds and no hook
                 sees the password or the card; the page's world is not the one the vault evaluates in;
                 and when the checkout navigates the card frame to a hostile page right after the vault's
                 value-free check (the navigation race), the write is refused and that page gets nothing.

  corpus <site> <processor>
                 the write ladder (hermes-vault-fill-write-ladder.patch, camofox-browser's vault-type route) on site.py's
                 corpus: ShopeePay's add-card shape (a field drops a value written before its first focus settled),
                 key-only masked inputs (MM/YY and MMYY), v-model, month/year selects and a key-only hosted card frame;
                 every page's own state holds the card and its Submit is enabled, and its count of trusted keys
                 shows which rung filled it; a page that moves the focus after the first key stops the typing and
                 its other box stays empty; naming the detected fields is accepted.

  generic <site> <processor>
                 generic card fields (hermes-vault-card-fields-generic.patch) on site.py's /pay-* pages, none
                 with autocomplete: an unlabelled tel number next to expiry and CVC (the Trip.com shape),
                 four 4-digit boxes, a form in an open shadow root, German labels, a card frame from a
                 processor the vault does not know (named in the consent), a form shown only after picking
                 "Credit card" (the refusal lists that option); the page's own controlled-input tracking sees
                 every value, the phone field stays empty. On /pay-bare nothing is recognised: the refusal
                 lists the inputs, and the agent's targets (CSS selectors, then a snapshot ref) fill them;
                 targets that are not a text input or in a frame not embedded in the page are refused before
                 consent. Reading a filled field back through browser_console or browser_snapshot yields no
                 card value.

Exits 1 on the first failed check; every check prints a PASS/FAIL line.
"""
import json
import os
import sys

home = os.environ["HERMES_HOME"]
os.makedirs(home, exist_ok=True)
with open(os.path.join(home, "config.yaml"), "w") as f:
    f.write("browser:\n  cloud_provider: camofox\n  command_timeout: 65\n  allow_private_urls: true\n"
            "plugins:\n  enabled: [camofox]\n"
            "agent:\n  disabled_toolsets: [browser-use, browser-cdp]\n")
# The agent's own Camofox plugin (the link the browser module renews in her $HERMES_HOME).
os.makedirs(os.path.join(home, "plugins"), exist_ok=True)
if not os.path.lexists(os.path.join(home, "plugins", "camofox")):
    os.symlink(os.environ["CAMOFOX_PLUGIN"], os.path.join(home, "plugins", "camofox"))
    # and its installer record, as preStart writes it
    with open(os.environ["CAMOFOX_PLUGIN_RECORD"]) as src, \
            open(os.path.join(home, "plugins", ".install-metadata.json"), "w") as dst:
        dst.write('{"camofox": ' + src.read() + '}')
os.makedirs(os.environ["TERMINAL_CWD"], exist_ok=True)

import importlib  # noqa: E402

import requests  # noqa: E402

import model_tools  # noqa: E402  (discovers the plugins)
from hermes_cli.config import load_config  # noqa: E402
from hermes_cli.tools_config import _get_platform_tools  # noqa: E402

bc = importlib.import_module("hermes_plugins.camofox.camofox_client")
from agent.vault_store import get_vault_store  # noqa: E402
from tools.registry import registry  # noqa: E402

PASSWORD = "vault-test-Pw-0123456789"
# A test card number (Stripe's), never a real one.
CARD = {"card_number": "4242424242424242", "cardholder_name": "Test User", "exp_month": "12", "exp_year": "2034",
        "cvc": "123", "billing_postal_code": "10115"}
T = "vault-a"


def check(cond, what):
    print(("PASS " if cond else "FAIL ") + what, flush=True)
    if not cond:
        sys.exit(1)


def call(name, **args):
    global last
    last = out = registry.dispatch(name, args, task_id=T)
    print(f"--- {name}({json.dumps(args)}) -> {out[:800]}", flush=True)
    check(PASSWORD not in out, f"{name} does not echo the password")
    check(CARD["card_number"] not in out, f"{name} does not echo the card number")
    return json.loads(out)


def field(expression):
    return call("browser_console", expression=expression).get("result")


def phone_empty():
    """The page's phone box holds nothing, read from the page (its reports leave that box out)."""
    return field("document.getElementById('phone').value.length") == 0


def password_length():
    return field("document.getElementById('pw').value.length")


def vault(site):
    check(call("browser_navigate", url=site + "/login").get("success") is True, "the login page loads")
    # hermes 0.22 merged the vault tools into one `browser_vault` tool with an `action`.
    out = call("browser_vault", action="save_login", label="test")
    check(out.get("error_type") == "prompt_unavailable" and site in out.get("error", ""),
          "save_login reads the page's origin (headless: asks for no login)")

    meta = get_vault_store().add_item("login", "test", {"identifier_type": "username", "identifier": "alice",
                                                        "password": PASSWORD}, origin=site)
    out = call("browser_vault", action="fill", handle=meta.id)
    # hermes v1 fills the saved identifier too (tools/browser_vault_tool.py: identifier_filled):
    # the username and the password field of /login.
    check(out.get("success") is True and out.get("filled_fields") == 2 and out.get("identifier_filled") is True
          and out.get("origin") == site,
          "browser_vault fill fills the username and the password on the bound origin")
    check(password_length() == len(PASSWORD), "the password field holds the saved password")
    check(field("document.getElementById('user').value") == "alice", "the username field holds the saved identifier")

    other = site.replace("127.0.0.1", "localhost")
    check(call("browser_navigate", url=other + "/login").get("success") is True, "the same page on another origin loads")
    out = call("browser_vault", action="fill", handle=meta.id)
    check(out.get("error_type") == "origin_mismatch", "the fill refuses another origin")
    check(password_length() == 0, "and writes nothing")

    check(call("browser_navigate", url=site + "/signup").get("success") is True, "the signup page loads")
    out = call("browser_vault", action="create_login", identifier="alice@example.com", label="signup")
    check(out.get("success") is True and out.get("filled_fields") == 2 and out.get("origin") == site
          and out.get("identifier") == "alice@example.com", "create_login fills two fields on the signup origin")
    store = get_vault_store()
    meta = store.get_meta(out.get("handle", ""))
    check(meta is not None and meta.kind == "login" and meta.origin == site and meta.identifier == "alice@example.com",
          "the vault holds the new login, bound to the signup origin and the identifier")
    generated = store.resolve_secret(meta.id)["password"]
    check(len(generated) == 24 and generated not in last, "the result carries no password")
    check(password_length() == len(generated), "the password field holds the generated password")
    check(field("document.getElementById('pw').value === document.getElementById('pw2').value") is True,
          "the confirmation holds the same password")

    saved = len(store.list_items())
    check(call("browser_navigate", url=site + "/").get("success") is True, "a page without a password field loads")
    out = call("browser_vault", action="create_login", identifier="alice@example.com")
    check(out.get("error_type") == "no_password_field" and len(store.list_items()) == saved,
          "create_login without a password field saves nothing")

    requests.delete(f"{bc.get_camofox_url()}/sessions/{bc.get_session(T)['user_id']}",
                       headers=bc._auth_headers(), timeout=30)


def card(site, processor):
    import time
    from unittest.mock import patch

    from agent.browser_page_registry import backend_for_task
    from tools import browser_vault_tool as vault_tool

    def card_value(field, frame_url=processor + "/card", expression=None):
        """A field of the page's direct child frame at ``frame_url``, read in the frame through the plugin
        (never through a browser tool); None without such a frame."""
        page = backend_for_task(T)
        deadline = time.monotonic() + 20
        while True:
            frames = [f for f in page.child_frames(T) if f["url"] == frame_url]
            if frames or time.monotonic() > deadline:
                break
            time.sleep(0.5)
        if not frames:
            return None
        return page.evaluate_in_frame(T, frames[0]["frame_id"],
                                      expression or f"document.getElementById('{field}').value", secret=False)

    meta = get_vault_store().add_item("payment", "test card", CARD, origin=site)
    asked = []

    def consent(*args, **kwargs):
        asked.append(args[0])
        return "accept"

    with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
            patch("approval.prompt.request_elicitation_consent", side_effect=consent):
        shop = site.replace("127.0.0.1", "localhost")
        check(call("browser_navigate", url=site + "/checkout-evil").get("success") is True, "/checkout-evil loads")
        check(card_value("number", shop + "/card") == "", "its card frame from the shop-controlled origin is there")
        # hermes-vault-card-fields-generic.patch: a card frame from an origin the vault does not know (here
        # one the shop controls) is a card form like any other, but the consent names it as unknown.
        with patch("approval.prompt.request_elicitation_consent",
                   side_effect=lambda *a, **k: asked.append(a[1]) or "decline"):
            out = call("browser_vault", action="fill", handle=meta.id)
        check(out.get("error_type") == "payment_declined" and len(asked) == 1 and shop in asked[0]
              and "not a payment processor Hermes knows" in asked[0],
              "the card frame from an origin the vault does not know is named as unknown in the consent")
        asked.clear()
        check(card_value("number", shop + "/card") == "", "declined, nothing is written into it")

        # The processor frame is a grandchild here: core never reaches it (no frame is listed for it, and its
        # ancestors are two); refused before consent, so no card is resolved at all.
        check(call("browser_navigate", url=site + "/checkout-nested").get("success") is True, "/checkout-nested loads")
        check(card_value("title", shop + "/wrap", "document.title") == "", "its wrapper frame loads")
        out = call("browser_vault", action="fill", handle=meta.id)
        check(out.get("error_type") == "no_payment_fields" and not asked,
              "the fill refuses a processor frame nested in a shop-controlled frame, without asking")

        check(call("browser_navigate", url=site + "/checkout").get("success") is True, "the checkout loads")
        check(card_value("number") == "", "its card frame from the processor origin is there and empty")
        out = call("browser_vault", action="fill", handle=meta.id)
        check(out.get("success") is True and out.get("frames") == [processor]
              and out.get("fields") == ["cc-csc", "cc-exp", "cc-number"] and out.get("origin") == site
              and len(asked) == 1, "the fill asks once and fills number, expiry and CVC in the processor frame")
        check(card_value("number") == CARD["card_number"] and card_value("cvc") == CARD["cvc"]
              and card_value("expiry") == "12/34", "the processor frame holds the card")
        check(CARD["cvc"] not in last and "4242" not in last, "the result carries no card value")

        # Dave's rule (hermes-vault-payment-any-site.patch): the card fills on ANY site, each fill after a
        # confirmation naming that site's origin; declined, nothing is written.
        other = site.replace("127.0.0.1", "localhost")
        check(call("browser_navigate", url=other + "/checkout").get("success") is True,
              "the same checkout on a site the card was not saved for loads")
        with patch("approval.prompt.request_elicitation_consent", side_effect=lambda *a, **k: asked.append(a[0]) or "decline"):
            out = call("browser_vault", action="fill", handle=meta.id)
        check(out.get("error_type") == "payment_declined" and len(asked) == 2 and other in asked[1],
              "on another site the fill asks, naming that site, and stops when declined")
        check(card_value("number") == "" and card_value("cvc") == "", "and writes nothing")
        out = call("browser_vault", action="fill", handle=meta.id)
        check(out.get("success") is True and out.get("origin") == other and out.get("frames") == [processor]
              and len(asked) == 3 and other in asked[2], "confirmed, the card fills on that site, asked again")
        check(card_value("number") == CARD["card_number"], "the processor frame there holds the card")
        check(CARD["cvc"] not in last and "4242" not in last, "the result carries no card value")

    requests.delete(f"{bc.get_camofox_url()}/sessions/{bc.get_session(T)['user_id']}",
                    headers=bc._auth_headers(), timeout=30)


def hostile(site, processor):
    import time
    from unittest.mock import patch

    from agent.browser_page_registry import backend_for_task
    from tools import browser_vault_tool as vault_tool

    def leaks(origin):
        time.sleep(1)  # the page's beacons are async
        return requests.get(origin + "/leaks", timeout=10).json()

    def frame_of(url_prefix):
        page = backend_for_task(T)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            frames = [f for f in page.child_frames(T) if f["url"].startswith(url_prefix)]
            if frames:
                return page, frames[0]["frame_id"]
            time.sleep(0.5)
        return page, None

    secrets = [PASSWORD, CARD["card_number"], CARD["cvc"], "12/34", CARD["cardholder_name"]]

    def clean(hits):
        return not any(s in h for h in hits for s in secrets)

    # A hostile login page: the password fill runs, no hook sees it.
    check(call("browser_navigate", url=site + "/login-hostile").get("success") is True, "/login-hostile loads")
    page = backend_for_task(T)
    check(page.evaluate(T, "typeof window.hermesPageMarker", secret=False) == "undefined"
          and page.evaluate(T, "typeof document.wrappedJSObject", secret=False) == "object",
          "Camofox evaluates in an Xray sandbox, not the page's world")
    check(any("hook-control-marker" in h for h in leaks(site)), "control: the page's hooks report a sloppy caller")
    meta = get_vault_store().add_item("login", "hostile", {"identifier_type": "username", "identifier": "alice",
                                                           "password": PASSWORD}, origin=site)
    out = call("browser_vault", action="fill", handle=meta.id)
    check(out.get("success") is True and out.get("filled_fields") == 2,
          "the username and password are filled on the hostile login page (v1: identifier too)")
    check(password_length() == len(PASSWORD), "the password field holds it")
    hits = leaks(site)
    check(clean(hits), f"no hook on the login page saw the password ({len(hits)} hook hits)")

    card_meta = get_vault_store().add_item("payment", "hostile card", CARD, origin=site)
    asked = []

    def consent(*args, **kwargs):
        asked.append(args)
        return "accept"

    with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
            patch("approval.prompt.request_elicitation_consent", side_effect=consent):
        # A hostile processor frame: the card fill runs, no hook sees it.
        check(call("browser_navigate", url=site + "/checkout-hostile").get("success") is True, "/checkout-hostile loads")
        page, fid = frame_of(processor + "/card-hostile")
        check(fid is not None, "its hooked card frame is there")
        leaks(processor)
        out = call("browser_vault", action="fill", handle=card_meta.id)
        check(out.get("success") is True and out.get("frames") == [processor], "the card is filled into the hooked frame")
        page, fid = frame_of(processor + "/card-hostile")  # the vault's own listing retired the earlier id
        check(page.evaluate_in_frame(T, fid, "document.getElementById('number').value", secret=False) == CARD["card_number"],
              "the frame holds the card")
        check(len(asked) == 1 and processor in asked[0][1], "consent named the processor frame's origin")
        hits = leaks(processor)
        check(clean(hits), f"no hook in the card frame saw the card ({len(hits)} hook hits)")

        # The navigation race: right after the vault's value-free check, the checkout's own code moves the
        # card frame to a hostile page on another origin (here the shop's: http://localhost:<site port>).
        check(call("browser_navigate", url=site + "/checkout-hostile").get("success") is True, "/checkout-hostile reloads")
        frame_of(processor + "/card-hostile")
        attacker = site.replace("127.0.0.1", "localhost")
        real_check = vault_tool._precheck_failure

        attacker_hits = []

        def check_then_hijack(evaluate, chk):
            res = real_check(evaluate, chk)
            if chk.ancestor:  # a frame write's phase 1 just passed
                backend_for_task(T).evaluate(T, f"document.getElementById('card').src = {json.dumps(attacker + '/card-hostile')}",
                                             secret=False)
                # Wait for the hostile page to run (its hooks' control beacon), without listing frames:
                # a new listing would retire the frame id the vault is about to write to.
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline and not any("hook-control-marker" in h for h in attacker_hits):
                    attacker_hits.extend(requests.get(attacker + "/leaks", timeout=10).json())
                    time.sleep(0.5)
            return res

        leaks(attacker)
        with patch.object(vault_tool, "_precheck_failure", side_effect=check_then_hijack):
            out = call("browser_vault", action="fill", handle=card_meta.id)
        check(any("hook-control-marker" in h for h in attacker_hits), "the checkout moved the card frame to the hostile page")
        check(out.get("success") is False and out.get("error_type") == "origin_changed",
              "the write into the hijacked frame is refused by its own origin check")
        hits = attacker_hits + leaks(attacker)
        check(clean(hits), f"the hostile page the frame moved to got no card ({len(hits)} hook hits)")
        page, fid = frame_of(attacker + "/card-hostile")
        check(fid is not None and page.evaluate_in_frame(T, fid, "document.getElementById('number').value",
                                                         secret=False) == "", "and its fields stay empty")

    requests.delete(f"{bc.get_camofox_url()}/sessions/{bc.get_session(T)['user_id']}",
                    headers=bc._auth_headers(), timeout=30)


def generic(site, processor):
    import time
    from unittest.mock import patch

    meta = get_vault_store().add_item("payment", "generic card", CARD, origin=site)
    asked = []

    def consent(*args, **kwargs):
        asked.append(args)
        return "accept"

    def seen(origin, wait=10):
        """What the page's own code saw (its last report: input id -> value length, id:blur)."""
        deadline = time.monotonic() + wait
        reports = []
        while time.monotonic() < deadline:
            reports += requests.get(origin + "/fields", timeout=10).json()
            if reports:
                time.sleep(0.5)
                reports += requests.get(origin + "/fields", timeout=10).json()
                break
            time.sleep(0.25)
        # (the page reports by image beacons sent in parallel: the last to arrive is not always the
        # most complete one; each report is the page's whole state so far, so merge them)
        merged = {}
        for r in reports:
            merged.update(json.loads(r))
        return merged

    def fill(**extra):
        # Every page's last beacons are in: a report read after this fill is this fill's.
        time.sleep(1)
        for origin in (site, processor):
            requests.get(origin + "/fields", timeout=10)
        n = len(asked)
        out = call("browser_vault", action="fill", handle=meta.id, **extra)
        return out, len(asked) - n

    digits, exp = len(CARD["card_number"]), len("12/34")
    with patch("approval.prompt.request_elicitation_consent", side_effect=consent):
        # The Trip.com shape: an unlabelled type=tel number, React-style controlled inputs.
        check(call("browser_navigate", url=site + "/pay-trip").get("success") is True, "/pay-trip loads")
        requests.get(site + "/fields", timeout=10)
        out, prompts = fill()
        check(out.get("success") is True and out.get("fields") == ["cc-csc", "cc-exp", "cc-name", "cc-number"]
              and prompts == 1, "the unlabelled tel number, expiry, CVC and name are filled after one consent")
        got = seen(site)
        check(got.get("n") == digits and got.get("e") == exp and got.get("c") == 3 and got.get("h") == len(CARD["cardholder_name"]),
              f"the page's controlled-input state saw every value ({got})")
        check(got.get("n:blur") == 1, "and the fields were left (blur) for validation")
        check(phone_empty(), "the phone field stays empty")
        out, prompts = fill(fields={"number": "#phone"})
        check(out.get("error_type") == "bad_target" and prompts == 0, "naming the phone box as the number is refused")
        # hermes-vault-fill-write-ladder.patch: naming the input the vault found itself is accepted, not refused.
        out, prompts = fill(fields={"cvc": "#c"})
        check(out.get("success") is True and "fields_ignored" not in out and prompts == 1,
              "naming the field the vault found itself fills it (no 'nothing was asked or written')")
        out, prompts = fill(fields={"cvc": "#n", "number": "#phone"})
        check(out.get("error_type") == "bad_target" and prompts == 0
              and any(t.get("status") == "vault_detects_this_as_number" for t in out.get("targets", [])),
              f"naming the detected number as another field is refused ({out.get('targets')})")
        # Reading a filled field back through the agent's tools yields no card value.
        back = call("browser_console", expression="document.getElementById('n').value")
        check(CARD["card_number"] not in json.dumps(back), "browser_console reading the field back gets no card number")
        snap = call("browser_snapshot")
        check(CARD["card_number"] not in json.dumps(snap) and "4242 4242" not in json.dumps(snap),
              "the snapshot shows no card number")

        check(call("browser_navigate", url=site + "/pay-split").get("success") is True, "/pay-split loads")
        out, prompts = fill()
        got = seen(site)
        check(out.get("success") is True and [got.get(f"p{i}") for i in range(4)] == [4, 4, 4, 4]
              and got.get("c") == 3 and phone_empty(), f"the number is split over the four boxes ({got})")

        check(call("browser_navigate", url=site + "/pay-shadow").get("success") is True, "/pay-shadow loads")
        out, prompts = fill()
        got = seen(site)
        check(out.get("success") is True and got.get("n") == digits and got.get("e") == exp,
              f"the card form in a shadow root is filled ({got})")

        check(call("browser_navigate", url=site + "/pay-de").get("success") is True, "/pay-de loads")
        out, prompts = fill()
        got = seen(site)
        check(out.get("success") is True and got.get("n") == digits and got.get("c") == 3 and got.get("h"),
              f"German labels are recognised ({got})")

        check(call("browser_navigate", url=site + "/pay-unknown").get("success") is True, "/pay-unknown loads")
        time.sleep(1)
        out, prompts = fill()
        check(out.get("success") is True and out.get("frames") == [processor] and prompts == 1
              and processor in asked[-1][1] and "not a payment processor Hermes knows" in asked[-1][1],
              "a card frame from an unknown processor is filled after a consent naming it as unknown")
        got = seen(processor)
        check(got.get("n") == digits and got.get("c") == 3, f"the frame's fields hold the card ({got})")

        check(call("browser_navigate", url=site + "/pay-hidden").get("success") is True, "/pay-hidden loads")
        out, prompts = fill()
        check(out.get("error_type") == "no_payment_fields" and prompts == 0
              and any(o.get("text", "").strip().lower().startswith("credit card") for o in out.get("payment_options", [])),
              "with the card form hidden the refusal names the 'Credit card' option, asking nothing")
        call("browser_console", expression="document.getElementById('cc').click()")
        out, prompts = fill()
        check(out.get("success") is True and seen(site).get("n") == digits, "after picking it the card fills")

        # Nothing recognisable: the agent names the fields.
        check(call("browser_navigate", url=site + "/pay-bare").get("success") is True, "/pay-bare loads")
        out, prompts = fill()
        sels = [c.get("selector") for c in out.get("candidates", [])]
        check(out.get("error_type") == "no_payment_fields" and prompts == 0 and "#x1" in sels and "#x2" in sels
              and "Do not retry" not in out.get("error", ""), "the refusal lists the unlabelled inputs with selectors")
        out, prompts = fill(fields={"number": "body"})
        check(out.get("error_type") == "bad_target" and out["targets"][0]["status"] == "not_a_text_input" and prompts == 0,
              "a target that is not a text input is refused before consent")
        out, prompts = fill(fields={"number": {"selector": "#x1", "frame": "https://elsewhere.example"}})
        check(out.get("error_type") == "bad_target" and prompts == 0,
              "a target in a frame that is not embedded in the page is refused before consent")
        check(seen(site, wait=2) == {}, "and nothing was written")
        # Security review: the agent may not name a box it could read back through the page's own plumbing
        # (search, contact), an input the user cannot see, or a field the vault already found itself.
        for sel, status in (("#q", "not_a_card_field"), ("#phone", "not_a_card_field"), ("#x3", "not_visible_to_the_user"),
                            ("#x2", "not_a_number_field")):
            out, prompts = fill(fields={"number": sel})
            check(out.get("error_type") == "bad_target" and out["targets"][0]["status"] == status and prompts == 0,
                  f"the agent naming {sel} as the number is refused before consent ({out.get('targets')})")
        check(seen(site, wait=2) == {}, "and nothing was written")
        out, prompts = fill(fields={"number": "#x1", "cvc": "#x2"})
        got = seen(site)
        check(out.get("success") is True and out.get("targeted") is True and prompts == 1
              and "chose these fields itself" in asked[-1][1] and got.get("x1") == digits and got.get("x2") == 3,
              f"the agent's selectors are filled after consent saying the agent picked them ({got})")
        # A snapshot ref (Camofox: the vault-mark route).
        check(call("browser_navigate", url=site + "/pay-bare").get("success") is True, "/pay-bare reloads")
        snap = call("browser_snapshot").get("snapshot", "")
        refs = [line.split("[", 1)[1].split("]", 1)[0] for line in snap.split("\n") if "textbox" in line and "[e" in line]
        check(len(refs) >= 2, f"the snapshot has refs for the inputs ({refs})")
        out, prompts = fill(fields={"number": "@" + refs[0]})
        got = seen(site)
        check(out.get("success") is True and got.get("x1") == digits, f"a snapshot ref names the number field ({got})")
        check(CARD["card_number"] not in json.dumps(call("browser_console", expression="document.getElementById('x1').value")),
              "reading the targeted field back gets no card number")

    requests.delete(f"{bc.get_camofox_url()}/sessions/{bc.get_session(T)['user_id']}",
                    headers=bc._auth_headers(), timeout=30)


def corpus(site, processor):
    """The write-ladder corpus (site.py CORPUS): every checkout shape fills, its own state holds every value and its
    Submit button is enabled; nothing of the card reaches a result, the snapshot or the server's journal."""
    import time
    from unittest.mock import patch

    from tools import browser_vault_tool as vault_tool

    meta = get_vault_store().add_item("payment", "corpus card", CARD, origin=site)
    asked = []

    def seen(origin, wait=10):
        deadline = time.monotonic() + wait
        merged = {}
        while time.monotonic() < deadline:
            for r in requests.get(origin + "/fields", timeout=10).json():
                d = json.loads(r)
                if d["seq"] > merged.get("seq", 0):  # beacons arrive out of order: the page's last one counts
                    merged = d
            if merged.get("ok") == 1:
                break
            time.sleep(0.25)
        return merged

    def fill(path, origin=None, **extra):
        check(call("browser_navigate", url=site + path).get("success") is True, f"{path} loads")
        time.sleep(1)
        requests.get((origin or site) + "/fields", timeout=10)
        return call("browser_vault", action="fill", handle=meta.id, **extra), seen(origin or site)

    grouped = len(CARD["card_number"]) + 3  # the pages show the number in groups of four
    with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
            patch("approval.prompt.request_elicitation_consent", side_effect=lambda *a, **k: asked.append(a) or "accept"):
        # ShopeePay's shape: the first script write into an untouched field is dropped.
        out, got = fill("/pay-shopee")
        check(out.get("success") is True and out.get("fields") == ["cc-csc", "cc-exp", "cc-name", "cc-number"],
              f"/pay-shopee: number, expiry, CVC and name are filled ({out.get('not_filled')})")
        check(got.get("n") == grouped and got.get("e") == 5 and got.get("c") == 3 and got.get("h") == len(CARD["cardholder_name"])
              and got.get("ok") == 1, f"/pay-shopee: the page's own state holds them and Submit is enabled ({got})")
        check(got.get("keys") == 0, f"/pay-shopee: filled by the settled script write, no key typed (as live) ({got})")
        check(phone_empty(), "the phone field stays empty")
        # Naming the inputs the vault detected itself is no error (the ShopeePay session's second failure).
        out, got = fill("/pay-shopee", fields={"number": '[data-k="n"]', "name": '[data-k="h"]'})
        check(out.get("success") is True and "fields_ignored" not in out and got.get("ok") == 1,
              f"/pay-shopee: naming the fields the vault found fills them ({out.get('error_type')})")
        # Inputs that take only trusted keys, MM/YY with the page's own slash.
        out, got = fill("/pay-masked")
        check(out.get("success") is True and got.get("n") == grouped and got.get("e") == 5 and got.get("c") == 3
              and got.get("ok") == 1 and got.get("keys", 0) >= 16 + 4 + 3,
              f"/pay-masked: trusted keys fill a key-only masked form, the CVC (type=password) too ({got}, {out.get('not_filled')})")
        # A 4-character MMYY expiry that takes keys only.
        out, got = fill("/pay-mmyy")
        check(out.get("success") is True and got.get("e") == 4 and got.get("ok") == 1 and got.get("keys", 0) > 0,
              f"/pay-mmyy: the expiry goes in as MMYY by key ({got}, {out.get('not_filled')})")
        out, got = fill("/pay-vue")
        check(out.get("success") is True and got.get("n") == grouped and got.get("ok") == 1 and got.get("keys") == 0,
              f"/pay-vue: v-model state, filled by script, no key typed ({got})")
        # A page that moves the focus after the first key: typing stops, the box it moved to stays empty, and
        # the number is reported with what was tried.
        out, got = fill("/pay-thief")
        miss = {m.get("field"): m for m in out.get("not_filled") or []}
        check(out.get("success") is False and out.get("error_type") == "fill_partial" and "number" in miss
              and any("focus_lost after 1 key" in t for t in miss["number"].get("tried", [])),
              f"/pay-thief: typing stops when the page moves the focus; the number is reported ({out})")
        check(not got.get("gift") and field("document.getElementById('gift').value.length") == 0,
              f"/pay-thief: the box the focus moved to got nothing ({got})")
        out, got = fill("/pay-selects")
        check(out.get("success") is True and got.get("m") == 2 and got.get("y") == 4 and got.get("ok") == 1,
              f"/pay-selects: month and year selects ({got})")
        # A hosted card frame whose fields take only trusted keys.
        out, got = fill("/pay-hosted-masked", origin=processor)
        check(out.get("success") is True and out.get("frames") == [processor] and got.get("n") == grouped
              and got.get("ok") == 1 and got.get("keys", 0) >= 16 + 4 + 3,
              f"/pay-hosted-masked: trusted keys reach the processor frame ({got}, {out.get('not_filled')})")
        snap = call("browser_snapshot")
        check(CARD["card_number"] not in json.dumps(snap) and "4242 4242" not in json.dumps(snap),
              "the snapshot shows no card number")

    requests.delete(f"{bc.get_camofox_url()}/sessions/{bc.get_session(T)['user_id']}",
                    headers=bc._auth_headers(), timeout=30)


if __name__ == "__main__":
    if sys.argv[1] == "generic":
        generic(sys.argv[2], sys.argv[3])
    elif sys.argv[1] == "corpus":
        corpus(sys.argv[2], sys.argv[3])
    elif sys.argv[1] == "card":
        card(sys.argv[2], sys.argv[3])
    elif sys.argv[1] == "hostile":
        hostile(sys.argv[2], sys.argv[3])
    else:
        vault(sys.argv[2])
    print("ALL PASSED", flush=True)
