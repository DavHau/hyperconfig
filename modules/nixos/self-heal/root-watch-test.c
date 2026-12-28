// Unit test of root-watch.c's Tang peer rule (check self-heal-peer-gate).
#define main watch_main
#include "root-watch.c"
#undef main

static int bad;
static void expect(const char *what, int got, int want) {
  printf("%s: %s\n", what, got == want ? "ok" : "FAILED");
  bad |= got != want;
}

int main(void) {
  double f = 1e6, w = 3600; // the disk fails at f
  expect("peer answers", may_restart(f + 1, f, f + 1, -1, w), 1);
  expect("lost with the disk, before the wait", may_restart(f + w - 1, f, f - 60, f, w), 0);
  expect("lost with the disk, after the wait", may_restart(f + w, f, f - 60, f, w), 1);
  expect("lost 300 s before: the wait counts from the failure", may_restart(f + w - 1, f, f - 300, f - 240, w), 0);
  expect("lost 300 s before, after the wait", may_restart(f + w, f, f - 300, f - 240, w), 1);
  expect("silent for 2000 s before", may_restart(f + 100 * w, f, f - 2000, f - 1940, w), 0);
  expect("silent for two days before", may_restart(f + 100 * w, f, f - 172800, f - 172740, w), 0);
  expect("never seen", may_restart(f + 100 * w, f, -1, 1, w), 0);
  expect("back after the failure, lost again", may_restart(f + 6000, f, f + 5000, f + 5060, w), 0);
  expect("back after the failure, lost for the wait", may_restart(f + 5060 + w, f, f + 5000, f + 5060, w), 1);
  return bad;
}
