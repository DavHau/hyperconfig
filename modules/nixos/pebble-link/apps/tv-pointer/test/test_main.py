#!/usr/bin/env python3
"""The app itself (../src/c/main.c) on the host, against a made-up SDK (./pebble.h), phone and arm: python3 test_main.py"""
import ctypes, os, struct, subprocess, tempfile, unittest

import test_pointer as tp

HERE = os.path.dirname(os.path.abspath(__file__))
SHIM = r"""
#include <pebble.h>
uint64_t f_ms; bool f_stored[8], f_popped, f_no_gyro, f_no_phone; Sent f_out[4096]; int f_light, f_lights, f_outs, f_vibes[512], f_nvibes; AppTimer f_timers[8]; TextLayer f_texts[2];
__typeof__(f_on) f_on;
#include "gyro.h"
static GyroRawData f_ring[4]; static uint32_t f_count;
bool gyro_service_enable(bool on) { (void)on; return true; }
uint32_t gyro_service_read(uint32_t from, GyroRawData *b, uint32_t max, uint32_t *first) {
  (void)from; if (f_no_gyro) return 0;
  const uint32_t n = max < 2 ? max : 2; memcpy(b, f_ring, n * sizeof(*b)); *first = f_count; f_count += n; return n;
}
#define main app_main
#include "main.c"
#undef main
void t_start(uint64_t ms, bool practised, bool right) { f_ms = ms; f_stored[PERSIST_PRACTISED] = practised; f_stored[PERSIST_RIGHT_WRIST] = right; app_main(); f_light = s_lit; }  // the made-up event loop ends at once, the app goes on
void t_two(const int16_t *v) {  // two samples: acc, gyro, acc, gyro
  AccelData a[2]; memset(a, 0, sizeof a);
  for (int i = 0; i < 2; i++) { a[i].x = v[6 * i]; a[i].y = v[6 * i + 1]; a[i].z = v[6 * i + 2]; memcpy(&f_ring[i], v + 6 * i + 3, 6); }
  f_ms += 20;
  for (int i = 0; i < 8; i++) if (f_timers[i].f && f_timers[i].at <= f_ms) { AppTimer t = f_timers[i]; f_timers[i].f = NULL; t.f(t.c); }
  if (!f_popped) f_on.acc(a, 2);
}
int t_outs(void) { return f_outs; }
int t_out(int i, uint8_t *b) { memcpy(b, f_out[i].data, 16); return f_out[i].size; }
void t_clear(void) { f_outs = 0; f_nvibes = 0; }
void t_confirm(bool ok) { if (ok) f_on.ok(NULL, NULL); else f_on.no(NULL, APP_MSG_SEND_TIMEOUT, NULL); }
void t_say(const uint8_t *d, int n) { DictionaryIterator i; memset(&i, 0, sizeof i); i.t.type = TUPLE_BYTE_ARRAY; i.t.length = n; memcpy(i.t.value->data, d, n); f_on.in(&i, NULL); }
void t_phone(bool there) { f_no_phone = !there; f_on.link.pebble_app_connection_handler(there); }
void t_focus(bool in) { f_on.focus(in); }
void t_press(int b) { f_on.button[b]((void *)(intptr_t)b, NULL); }
void t_hold(void) { f_on.held(NULL, NULL); }
void t_shift(int ms) { f_ms += ms; for (int i = 0; i < 8; i++) f_timers[i].at += ms; }
void t_gyro(bool on) { f_no_gyro = !on; }
int t_light(void) { return f_light; }
int t_lights(void) { return f_lights; }
void t_palm(void) { f_light = 0; }
void t_no_samples(int ms) { for (; ms > 0; ms -= 20) { f_ms += 20; for (int i = 0; i < 8; i++) if (f_timers[i].f && f_timers[i].at <= f_ms) { AppTimer t = f_timers[i]; f_timers[i].f = NULL; t.f(t.c); } } }
bool t_popped(void) { return f_popped; }
bool t_stored(int k) { return f_stored[k]; }
const char *t_text(int i) { return f_texts[i].text; }
int t_vibes(int *v) { memcpy(v, f_vibes, sizeof f_vibes); return f_nvibes; }
"""
HELLO, MOVE, CLICK, SCROLL, KEY, STOP, ALIVE = range(1, 8)
READY, TV_OFF, TV_GONE, UNREACHABLE = 2, 3, 4, 7
NOW = 1798407600_000  # the lower 32 bits are above 2^31, as they are in December 2026
_dir = tempfile.mkdtemp()


def build():
    parts = []
    # One object per file: their helpers share names
    for f in ("pointer.c", "gesture.c", "remote.c", "practice.c", None):
        out = os.path.join(_dir, f"{f or 'app'}.o")
        cmd = [os.environ.get("CC", "cc"), "-c", "-fPIC", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", "-Wno-unused-function", "-Wno-return-type",
               "-fsanitize=undefined", "-fno-sanitize-recover=undefined", "-I", HERE, "-I", tp.SRC, "-o", out]
        subprocess.run(cmd + ([os.path.join(tp.SRC, f)] if f else ["-x", "c", "-"]), input=None if f else SHIM.encode(), check=True)
        parts.append(out)
    return parts


PARTS = build()


class App:
    """The app with a phone that confirms, a TV that answers, and an arm."""
    count = 0

    def __init__(self, practised=True, now=NOW, left=True, stored_right=False, tv=True, pitch=0):
        App.count += 1  # a library of its own: the app keeps its state in statics
        so = os.path.join(_dir, f"app{App.count}.so")
        subprocess.run([os.environ.get("CC", "cc"), "-shared", "-fsanitize=undefined", *PARTS, "-o", so], check=True)
        self.lib = ctypes.CDLL(so)
        self.lib.t_start.argtypes = [ctypes.c_uint64, ctypes.c_bool, ctypes.c_bool]
        self.lib.t_text.restype = ctypes.c_char_p
        self.lib.t_popped.restype = self.lib.t_stored.restype = ctypes.c_bool
        self.arm, self.raw = tp.Arm(left, pitch=pitch, noise=1), []
        outer = self

        class Tap:
            def pointer_sample(self, p, a, g, hold): outer.raw += [*a, *g]
            def gesture_sample(self, *a): return 0
        self.tap = Tap()
        self.tv, self.reach, self.said, self.seen, self.vibes, self.t = tv, True, [], 0, [], 0
        self.ready_after, self.dialled, self.session = 0, None, None
        self.lib.t_start(now, practised, stored_right)

    def do(self, f, *a, **k):
        """Moves the arm; every 20 ms the app gets its samples and the phone acts."""
        real, tp.LIB = tp.LIB, self.tap
        try:
            f(*a, **k)
        finally:
            tp.LIB = real
        while len(self.raw) >= 12:
            part, self.raw = self.raw[:12], self.raw[12:]
            self.lib.t_two((ctypes.c_int16 * 12)(*part))
            self.t += 20
            self.phone()
        return self

    def go(self, seconds, **k): return self.do(self.arm.go, seconds, **k)
    def burst(self): return self.do(self.arm.burst).go(1)
    def flick(self):
        s = -1 if self.arm.left else 1
        return self.go(0.25, roll=s * 360).go(0.25, roll=-s * 360).go(1)

    def phone(self):
        while self.seen < self.lib.t_outs():
            if not self.reach: return
            b = (ctypes.c_uint8 * 16)()
            n = self.lib.t_out(self.seen, b)
            m = bytes(b[:n])
            self.seen += 1
            self.said.append((self.t, m))
            if m[0] == HELLO:
                self.session, self.dialled = m[1], self.t
            self.lib.t_confirm(True)
        if self.dialled is not None and self.t - self.dialled >= self.ready_after:
            self.dialled = None
            self.answer(0x81, READY if self.tv else TV_OFF)
            if not self.tv: self.answer(0x81, UNREACHABLE)  # an older phone app
        v = (ctypes.c_int * 512)()
        n = self.lib.t_vibes(v)
        self.vibes += v[:n]
        self.lib.t_clear()
        self.seen = 0

    def answer(self, kind, *v):
        d = bytes([kind, self.session, *v])
        self.lib.t_say((ctypes.c_uint8 * len(d))(*d), len(d))

    def of(self, kind): return [m for _, m in self.said if m[0] == kind]
    @property
    def word(self): return self.lib.t_text(0).decode()
    @property
    def hint(self): return self.lib.t_text(1).decode()

    def pointing(self):
        self.go(0.5).go(0.4, yaw=-100).go(3)
        return self


class Main(unittest.TestCase):
    def test_a_burst_clicks_whenever_the_tv_was_ready_and_whatever_the_date(self):
        for now in (NOW, NOW + 20 * 86400_000):
            for after in (0, 400, 1000, 1600, 1900, 2500, 6000):
                with self.subTest(now=now, after=after):
                    a = App(now=now)
                    a.ready_after = after
                    a.go(0.5).go(0.4, yaw=-100).go(after / 1000 + 1)
                    self.assertEqual((a.word, a.vibes), ("Pointing", [1]))
                    for n in range(1, 4):
                        a.go(0.3, yaw=20 if n % 2 else -20).go(0.5).burst()
                        self.assertEqual(len(a.of(CLICK)), n)

    def test_while_connecting_the_phone_is_not_left_in_silence(self):
        a = App()
        a.ready_after = 6000
        a.go(7)
        times = [t for t, _ in a.said if t < 6000]
        self.assertLess(max(y - x for x, y in zip(times, times[1:])), 1000)
        self.assertEqual(len(a.of(HELLO)), 1)
        self.assertNotEqual(a.word, "Connecting")

    def test_the_first_reason_stays(self):
        self.assertEqual(App(tv=False).go(0.5).word, "TV is off")

    def test_with_the_tv_off_it_tries_every_five_seconds_and_closes(self):
        for swing in (0, 100):
            with self.subTest(swing=swing):
                a = App(tv=False).go(0.5).go(0.4, yaw=-swing)
                seconds = 1
                while not a.lib.t_popped() and seconds < 400:
                    a.go(1)
                    seconds += 1
                self.assertLess(seconds, 190)
                self.assertGreater(seconds, 150)
                times = [t for t, m in a.said if m[0] == HELLO]
                self.assertLess(max(y - x for x, y in zip(times, times[1:])), 5500)
                self.assertLess(len(times), 45)

    def test_out_of_reach_is_said_soon_and_goes_on_by_itself_but_paused(self):
        for by_event, gap in ((True, 2), (True, 10), (False, 2), (False, 10)):
            with self.subTest(by_event=by_event, gap=gap):
                a = App().pointing().go(0.3, yaw=20)
                self.assertEqual(a.word, "Pointing")
                a.vibes.clear()
                old = a.session
                a.reach = False
                if by_event: a.lib.t_phone(False)
                a.go(1.3, yaw=5)
                self.assertEqual(a.word, "No phone")
                a.go(gap - 1.3)
                a.reach = True
                a.phone()
                if by_event: a.lib.t_phone(True)
                a.go(13)
                self.assertNotEqual(a.session, old)
                self.assertEqual(a.word, "Pointer paused")
                self.assertEqual(a.vibes, [9])
                a.go(0.25, pitch=-140).go(1).go(0.25, pitch=140).go(0.6)
                self.assertEqual(a.word, "Pointing")

    def test_setting_the_clock_ends_nothing(self):
        for ms in (-5000, -520, -50, 600, 5000, 3600_000, -3600_000):
            with self.subTest(ms=ms):
                a = App().pointing().go(0.3, yaw=20)
                old = a.session
                a.lib.t_shift(ms)
                a.go(3, yaw=5)
                self.assertEqual((a.word, a.session), ("Pointing", old))
                at = [int.from_bytes(m[2:6], "little") for _, m in a.said if m[0] not in (HELLO, STOP)]
                self.assertTrue(all(((y - x) & 0xFFFFFFFF) < 0x80000000 for x, y in zip(at, at[1:])), "never backwards")

    def test_no_long_wait_when_the_tv_was_just_switched_on(self):
        a = App(tv=False).go(40)
        a.ready_after = 10**9
        n = len(a.of(HELLO))
        while len(a.of(HELLO)) == n: a.go(0.1)
        a.answer(0x81, TV_GONE)
        a.go(7)
        self.assertEqual(len(a.of(HELLO)), n + 2)

    def test_no_long_wait_after_many_failures_either(self):
        a = App()
        a.ready_after = 10**9

        def say(state):
            n = len(a.of(HELLO))
            while len(a.of(HELLO)) == n: a.go(0.1)
            a.answer(0x81, state)
        a.go(0.5)
        a.answer(0x81, TV_GONE)
        for _ in range(4): say(TV_GONE)
        say(TV_OFF)
        say(TV_GONE)
        n = len(a.of(HELLO))
        a.go(7)
        self.assertEqual(len(a.of(HELLO)), n + 1)

    def test_a_gyroscope_that_stops_is_said_and_the_app_closes(self):
        for tv in (True, False):
            with self.subTest(tv=tv):
                a = App(tv=tv).pointing()
                a.lib.t_gyro(False)
                a.go(4)
                self.assertEqual((a.word, a.hint), ("No gyroscope", "It stopped. Restart the watch."))
                if tv: self.assertEqual(a.said[-1][1][0], STOP)
                n = len(a.of(HELLO))
                a.go(31)
                self.assertTrue(a.lib.t_popped())
                self.assertEqual(len(a.of(HELLO)), n)

    def test_started_by_accident_it_closes_and_practice_comes_again(self):
        for pitch in (0, -90):
            with self.subTest(pitch=pitch):
                a = App(practised=False, pitch=pitch).go(290)
                self.assertFalse(a.lib.t_popped())
                a.go(20)
                self.assertTrue(a.lib.t_popped())
                self.assertEqual((a.said, a.lib.t_stored(2)), ([], False))

    def test_a_lesson_waits_with_the_light_on(self):
        for skip in range(4):
            with self.subTest(lesson=skip + 1):
                a = App(practised=False)
                for _ in range(skip): a.lib.t_press(2)
                a.go(4)
                word, hints = a.word, set()
                for _ in range(240):  # 4 minutes
                    a.go(1)
                    hints.add(a.hint)
                    self.assertEqual((a.word, a.lib.t_light()), (word, 1))
                self.assertEqual(word, f"Practice {skip + 1}/4")
                self.assertEqual(len(hints), 2)
                a.lib.t_press(0)
                self.assertEqual(a.lib.t_light(), 0)

    def test_whoever_moves_keeps_the_practice_but_not_for_ever(self):
        a = App(practised=False)
        for _ in range(14 * 6): a.go(0.5, yaw=30).go(0.5, yaw=-30).go(9)
        self.assertFalse(a.lib.t_popped())
        self.assertEqual(a.lib.t_light(), 1)
        for _ in range(2 * 6): a.go(0.5, yaw=30).go(0.5, yaw=-30).go(9)
        self.assertEqual((a.lib.t_popped(), a.lib.t_light(), a.lib.t_stored(2)), (True, 0, False))

    def test_the_light_goes_back_even_without_samples(self):
        a = App(practised=False).go(1)
        a.lib.t_no_samples(290_000)
        self.assertEqual((a.lib.t_popped(), a.lib.t_light()), (False, 1))
        a.lib.t_no_samples(15_000)
        self.assertEqual((a.lib.t_popped(), a.lib.t_light()), (True, 0))

    def test_a_palm_on_the_glass_does_not_leave_the_lesson_dark(self):
        a = App(practised=False).go(1)
        a.lib.t_palm()
        a.go(2.1)
        self.assertEqual(a.lib.t_light(), 1)

    def test_the_light_stays_on_while_a_message_is_shown(self):
        a = App(tv=False).go(0.5)
        for _ in range(150):
            a.go(1)
            self.assertEqual(a.lib.t_light(), 1, a.word)
        while not a.lib.t_popped(): a.go(1)
        self.assertEqual(a.lib.t_light(), 0)

    def test_while_pointing_only_a_new_text_lights_it(self):
        a = App()
        a.go(1)
        self.assertEqual(a.lib.t_light(), 1)
        a.pointing().go(2)
        self.assertEqual((a.word, a.lib.t_light()), ("Pointing", 0))
        n = a.lib.t_lights()
        a.go(0.4, yaw=20).go(1)
        self.assertEqual(a.lib.t_lights(), n)
        a.go(0.25, pitch=-140).go(1)
        self.assertEqual((a.word, a.lib.t_lights()), ("Pointer paused", n + 1))
        a.go(30)
        self.assertEqual((a.lib.t_lights(), a.lib.t_light()), (n + 1, 0))
        a.reach = False
        a.go(1.5)
        self.assertEqual((a.word, a.lib.t_light()), ("No phone", 1))

    def test_the_light_waits_until_the_arm_rests(self):
        """Lighting stops the app for a moment, and with it the samples: a flick would be lost."""
        a = App().pointing().go(0.3, yaw=20).go(3)
        n = a.lib.t_lights()
        a.go(0.25, pitch=-140).go(0.8, yaw=30)
        self.assertEqual((a.word, a.lib.t_lights()), ("Pointer paused", n))
        a.go(0.6)
        self.assertEqual(a.lib.t_lights(), n + 1)

    def test_the_arrow_coming_and_going_in_a_film_lights_nothing(self):
        a = App().pointing().go(2)
        a.answer(0x83, 1)
        a.go(4)
        n, words = a.lib.t_lights(), set()
        for i in range(10):
            words.add(a.go(4).word)
            words.add(a.go(0.3, yaw=20 if i % 2 else -20).word)
        self.assertEqual((words, a.lib.t_lights()), ({"Pointing", "Arrow hidden"}, n))

    def test_neither_scrolling_nor_going_on_lights_the_watch(self):
        a = App().pointing().go(0.3, yaw=20).go(2)
        n = a.lib.t_lights()
        a.go(0.8, pitch=-28).go(0.6)
        self.assertEqual(a.word, "Scrolling")
        a.go(0.8, pitch=28).go(1)
        self.assertEqual((a.word, a.lib.t_lights()), ("Pointing", n))
        a.go(0.25, pitch=-140).go(2)
        self.assertEqual((a.word, a.lib.t_lights()), ("Pointer paused", n + 1))
        a.go(0.25, pitch=140).go(2)
        self.assertEqual((a.word, a.lib.t_lights()), ("Pointing", n + 1))

    def test_an_app_without_an_arrow_is_said(self):
        a = App().pointing()
        a.answer(0x84, 1)
        for _ in range(12):  # also after a rest, when an arrow would hide
            a.go(1)
            self.assertEqual((a.word, a.hint), ("Selecting", "Arm: move selection\nBurst open: OK\nPalm flick: Back"))
        n = len(a.of(3))
        a.burst()
        self.assertEqual(len(a.of(3)), n + 1)
        a.answer(0x84, 0)
        a.go(0.3, yaw=20).go(0.5)
        self.assertEqual(a.word, "Pointing")

    def test_paused_always_says_how_to_go_on(self):
        a = App().pointing().go(0.25, pitch=-140).go(1)
        seen = set()
        for _ in range(20):
            a.go(0.5)
            self.assertEqual(a.word, "Pointer paused")
            first, second = a.hint.split("\n")
            self.assertEqual(first, "Raise your arm to go on.")
            self.assertLessEqual(len(second), 24)
            seen.add(second)
        self.assertEqual(len(seen), 2)

    def test_what_is_playing_may_be_said_before_ready(self):
        a = App()
        a.ready_after = 10**9
        a.go(0.5)
        a.answer(0x83, 1)
        a.answer(0x81, READY)
        a.go(0.4, yaw=-100).go(1).go(0.3, yaw=20)
        self.assertIn("pause", a.hint)

    def test_no_frame_before_the_arm_has_aimed(self):
        a = App().pointing()
        x = struct.unpack("<BBIHH", a.of(MOVE)[-1])[3]
        self.assertTrue(x & 0x8000)
        a.go(0.4, yaw=25)
        x = struct.unpack("<BBIHH", a.of(MOVE)[-1])[3]
        self.assertFalse(x & 0x8000)
        self.assertGreater(x, 960)

    def test_after_a_notification_the_arm_has_to_be_raised(self):
        a = App().pointing()
        a.lib.t_focus(False)
        a.go(0.25, pitch=-140).go(1).go(0.25, pitch=140).go(1)
        a.lib.t_focus(True)
        a.go(1)
        self.assertEqual(a.word, "Pointer paused")

    def test_practice_finds_the_wrist_reaches_nobody_and_then_connects(self):
        for left in (True, False):
            for stored in (True, False):
                with self.subTest(left=left, stored=stored):
                    a = App(practised=False, left=left, stored_right=stored, pitch=-90)
                    a.go(1.2).go(0.5, pitch=180).go(0.6).go(0.5, yaw=-22, pitch=-13).go(0.5).go(1, yaw=22, pitch=13).go(0.5)
                    self.assertEqual(a.word, "Practice 3/4")
                    a.burst().burst().burst()
                    self.assertEqual(a.word, "Practice 4/4")
                    a.flick()
                    self.assertEqual(a.said, [])
                    a.flick()
                    self.assertEqual(len(a.of(HELLO)), 1)
                    self.assertEqual((a.lib.t_stored(1), a.lib.t_stored(2)), (not left, True))

    def test_skipping_with_the_button_never_leaves_the_table(self):
        for gyro in (True, False):
            with self.subTest(gyro=gyro):
                a = App(practised=False)
                a.lib.t_gyro(gyro)
                for _ in range(9):
                    a.lib.t_press(2)
                    a.go(0.1)
                self.assertEqual(a.word, "Skipped")
                a.lib.t_gyro(True)
                a.go(3.5)
                self.assertEqual(len(a.of(HELLO)), 1)

    def test_a_burst_counts_before_anything_has_vibrated(self):
        for now in (NOW, NOW + 20 * 86400_000):
            with self.subTest(now=now):
                a = App(practised=False, now=now)
                for _ in range(2):
                    a.lib.t_press(2)
                a.go(4)
                self.assertEqual((a.word, a.vibes), ("Practice 3/4", []))
                a.burst()
                self.assertEqual(a.vibes, [1])

    def test_practising_again_ends_the_session_first(self):
        a = App().pointing()
        a.lib.t_hold()
        a.go(1)
        self.assertEqual(a.said[-1][1][0], STOP)
        self.assertEqual(a.word, "Practice 1/4")

    def test_leaving_says_goodbye(self):
        a = App().pointing()
        a.lib.t_press(0)
        a.go(1)
        self.assertEqual(a.said[-1][1][0], STOP)
        self.assertTrue(a.lib.t_popped())


if __name__ == "__main__":
    unittest.main()
