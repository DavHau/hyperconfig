# Firefox prefs that make the built-in, on-device page translation
# (Firefox Translations: Bergamot models run locally; only the one-time
# model download per language pair comes from Mozilla's CDN) offer itself
# on pages that render their text late (single-page shops like
# shopee.co.th).
#
# Why: Firefox decides once per page whether to offer translation, from a
# text sample taken at load. If the sample has under 1000 characters it
# retries `max_retries` times (500 ms, 1 s, 1.5 s, ... apart; default 3,
# about 3 s). A shop whose product text arrives later is then sampled
# empty, identified as English "not confident", the translate button
# stays hidden and nothing re-checks. 7 retries wait up to about 14 s.
# The cost: on a genuinely short page, opening "Translate page..." in the
# first ~14 s after load waits for that sampling to end.
#
# Only this pref: translations, the offer popup and "Translate selection"
# are on by default in Firefox, and pinning them in user.js would undo
# Dave's own toggles in the translations panel at every start.
#
# Plain data, used by ../../home-manager/firefox.nix (profile user.js on
# amy, som, vit) and ./default.nix (system policy on joy); checked by
# ./check.nix (checks.x86_64-linux.firefox-translations).
{
  "dom.document_language_metadata.max_retries" = 7;
}
