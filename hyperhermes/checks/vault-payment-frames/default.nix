# Offline check of the vault's hosted card-field fill on the patched hermes
# package (the three hermes-vault-payment patches in modules/core/patches): the
# patches' own pytest files (the wheel drops tests/, so they are taken from
# the patches) against the installed modules: consent only for a checkout
# that can take a card (#126889), card tokens written only into a known
# processor's frame embedded directly in the bound page (#136981), the same
# over a plugin page backend (Camofox), refused for a frame from another
# origin, a nested one, srcdoc/about:blank/data: frames and a processor URL
# whose document is not the processor's; no card value in a result. The
# browser check (../browser) runs it against a real Camofox. No network.
#
# Isolation (hermes-vault-fill-isolated-world.patch): every fill script runs
# in a CDP isolated world after a value-free check; run in a node document
# whose every built-in is hooked and walks fn.caller, the scripts leak
# nothing (the shipped #136981 guard does: the control), and a frame or page
# that moves to the attacker after the check gets nothing. The upstream
# test files whose fakes the patch extends run too.
#
# Any site (hermes-vault-payment-any-site.patch, Dave's rule): a card or
# address fills on a site it was not saved for only after a confirmation
# naming that site, asked on every fill and never remembered; declined,
# nothing is resolved or written; logins and codes on another origin are
# still refused before anything is resolved.
#
# Generic card fields (hermes-vault-card-fields-generic.patch): an unlabelled
# tel card number (the Trip.com shape), split 4x4 boxes, other languages,
# class/data-* attributes, a card frame from an unknown processor (named in
# the consent), a look-alike form in a second frame gets nothing, agent
# targets (selectors, refs) and their refusals (not found, ambiguous, not a
# text input, a frame not embedded directly), pieces registered for redaction.
#
# Write ladder (hermes-vault-fill-write-ladder.patch): per field, a script write, the same after focus
# settled (a form that drops the first write), trusted keys through the page backend (masked inputs; the
# digits alone for an expiry the plain value did not fit), each read back; a field none fills is listed
# with what was tried and no value; passwords never typed; a detected field named by the agent is accepted.
#
# No redaction oracle (hermes-vault-redaction-no-oracle.patch): only card
# numbers and values of 8+ characters (12+ if digits only) enter the global
# substring scrub; CVC, expiry, postcode and OTP codes pass unredacted.
#
# Vault broker client (hermes-vault-broker-client.patch): without root's
# marker the file vault as before; with it, every call goes to the broker
# for the store's home, a server of the caller's own uid is refused, an
# unreachable broker fails closed (no local vault minted). The broker
# itself: ../vault-broker.
# Owner pre-approval (hermes-vault-owner-preapproval.patch): the matcher
# (origin and look-alikes, total and currency, card, agent, profile, frames,
# expiry), single use under concurrent fills, and the fill taking one in place
# of the prompt (noted in the result; the total-changed guard still applies).
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-vault-payment-frames-check";
  nativeBuildInputs = [ pkgs.nodejs ];
  tests = [
    "tests/tools/test_browser_vault_payment_consent.py"
    "tests/tools/test_vault_payment_iframe.py"
    "tests/tools/test_vault_payment_iframe_page_backend.py"
    "tests/tools/test_vault_fill_hostile_page.py"
    "tests/tools/test_browser_vault_origin_guard.py"
    "tests/bots/desktop/test_bot_desktop_browser_fence.py"
    "tests/tools/test_browser_vault_page_backend.py"
    "tests/tools/test_vault_card_fields_generic.py"
    "tests/tools/test_vault_fill_write_ladder.py"
    "tests/tools/test_browser_vault.py"
    "tests/tools/test_browser_vault_trusted_typing.py"
    "tests/agent/test_vault_fill_scripts.py"
    "tests/agent/test_vault_redaction_no_oracle.py"
    "tests/agent/test_vault_broker_client.py"
    "tests/agent/test_vault_owner_preapproval.py"
  ];
}
