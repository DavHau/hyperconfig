#!/usr/bin/env python3
"""The pointer maths (../src/c/pointer.c) against a simulated forearm: python3 test_pointer.py

The arm is a rotation matrix in the room (x right, y towards the TV, z up); what the sensors would show is derived
from it here, not with the formulas of the code under test. Synthetic movements prove the maths, nothing about gestures.
"""
import ctypes, math, os, random, subprocess, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "src", "c")
DT = 0.01
GYRO_MAX = 573 * 32  # seen on the watch: it shows no more than that, and a quick turn of the hand is faster


def build():
    out = os.path.join(tempfile.mkdtemp(), "pointer.so")
    shim = """
#include "pointer.c"
#define absf g_absf
#define minf g_minf
#define maxf g_maxf
#include "gesture.c"
#undef absf
#undef maxf
#define absf r_absf
#define maxf r_maxf
#include "remote.c"
#include "practice.c"
#include <stdlib.h>
Gesture *t_gesture(void) { Gesture *g = malloc(sizeof *g); gesture_init(g); return g; }
Pointer *t_new(int left) { Pointer *p = malloc(sizeof *p); pointer_init(p, left); return p; }
Practice *t_practice(int left) { Practice *p = malloc(sizeof *p); practice_init(p, left); return p; }
int t_lesson(const Practice *p) { return p->lesson * 10 + p->done; }
int t_hint(const Practice *p) { return practice_needs_hint(p); }
Remote *t_remote(int left) { Remote *r = malloc(sizeof *r); remote_init(r, left); remote_link(r, true); return r; }
int t_moved(const Remote *r) { return r->moved; }
int t_left(const Practice *p) { return p->left; }
int t_over(const Practice *p) { return practice_over(p); }
const Pointer *t_pointer(const Remote *r) { return &r->pointer; }
void t_playing(Remote *r, int v) { r->playing = v; }
void t_keys(Remote *r, bool v) { r->keys = v; }
int t_mode(const Remote *r) { return r->mode; }
int t_leave(const Remote *r) { return r->leave; }
int t_take(Remote *r, int *v) {
  if (r->tick) { v[1] = r->tick; r->tick = 0; v[0] = 9; return 1; }
  if (!r->num_actions) return 0;
  const Action a = r->actions[0];
  memmove(r->actions, r->actions + 1, sizeof(Action) * --r->num_actions);
  v[0] = a.kind; v[1] = a.x; v[2] = a.y; v[3] = a.dx; v[4] = a.dy; v[5] = a.ago; v[6] = a.key;
  return 1;
}
float t_get(const Pointer *p, int i) { const float v[] = {p->x, p->y, p->pitch, p->roll_speed, p->arm_speed, p->past_edge[0], p->past_edge[1], p->still}; return v[i]; }
"""
    subprocess.run([os.environ.get("CC", "cc"), "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", "-Werror", "-I", SRC, "-x", "c", "-", "-o", out],
                   input=shim, text=True, check=True)
    lib = ctypes.CDLL(out)
    lib.t_new.restype = ctypes.c_void_p
    lib.t_remote.restype = lib.t_pointer.restype = lib.t_practice.restype = ctypes.c_void_p
    for f in (lib.t_lesson, lib.t_hint, lib.t_left, lib.t_over, lib.t_moved, lib.remote_pause): f.argtypes = [ctypes.c_void_p]
    lib.practice_sample.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_bool]
    for f in (lib.t_pointer, lib.t_mode, lib.t_leave): f.argtypes = [ctypes.c_void_p]
    lib.remote_link.argtypes = [ctypes.c_void_p, ctypes.c_bool]
    lib.t_playing.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.t_keys.argtypes = [ctypes.c_void_p, ctypes.c_bool]
    lib.t_take.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    lib.remote_sample.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_bool]
    lib.t_gesture.restype = ctypes.c_void_p
    lib.gesture_sample.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_bool]
    lib.t_get.restype = ctypes.c_float
    lib.t_get.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.pointer_sample.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_bool]
    lib.pointer_aim.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_void_p]
    lib.pointer_aim.restype = ctypes.c_bool
    return lib


LIB = build()
KINDS = ["none", "onset", "reject", "click", "turn", "held", "end"]


def cross(a, b): return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
def dot(a, b): return sum(i * j for i, j in zip(a, b))


def turn(v, axis, degrees):
    """v turned about a unit axis (Rodrigues)."""
    c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
    k = dot(axis, v) * (1 - c)
    x = cross(axis, v)
    return [v[i] * c + x[i] * s + axis[i] * k for i in range(3)]


class Arm:
    """A watch on a forearm that points at the TV."""

    def __init__(self, left=True, pitch=0.0, roll=0.0, bias=(0, 0, 0), noise=0.0, seed=1):
        self.r, self.done, self.lessons = None, [], None
        self.p, self.g, self.seen, self.blind, self.t = LIB.t_new(left), LIB.t_gesture(), [], False, 0
        self.left, self.bias, self.noise, self.rnd = left, bias, noise, random.Random(seed)
        self.yaw, self.pitch, self.roll = 0.0, pitch, roll
        self.axes = self.pose()

    def pose(self):
        """The watch's x, y, z axes in the room. yaw: to the right, pitch: up, roll: clockwise for the wearer."""
        fwd = [0, 1, 0]
        up = [0, 0, 1]
        right = [1, 0, 0]
        fwd, up = turn(fwd, right, self.pitch), turn(up, right, self.pitch)
        up = turn(up, fwd, self.roll)
        fwd, up = turn(fwd, [0, 0, 1], -self.yaw), turn(up, [0, 0, 1], -self.yaw)
        x = fwd if self.left else [-c for c in fwd]
        return [x, cross(up, x), up]

    def thumb(self):
        """Thumb direction in the room: palm down it points inwards."""
        y = self.axes[1]
        return [-c for c in y]  # left wrist: y points to the wearer's left, right wrist: to his right

    def step(self, yaw=0.0, pitch=0.0, roll=0.0, push=(0, 0, 0), hold=False):
        """One sample later; rates in degrees per second, push = other acceleration in g, in the room."""
        old = self.axes
        self.yaw += yaw * DT
        self.pitch += pitch * DT
        self.roll += roll * DT
        new = self.axes = self.pose()
        # Small turn between the two poses, about axes of the room, then seen from the watch
        w = [0, 0, 0]
        for a, b in zip(old, new):
            c = cross(a, b)
            w = [w[i] + c[i] / 2 for i in range(3)]
        w = [math.degrees(dot(w, ax)) / DT for ax in new]
        force = [push[0], push[1], push[2] + 1]
        n = lambda s: self.rnd.gauss(0, s) if self.noise else 0
        acc = [round(-1000 * dot(force, ax) + n(5.5 * self.noise)) for ax in new]  # points down: -1000 on z, lying face up
        gyr = [round(32 * -(w[i] + self.bias[i] + n(0.075 * self.noise))) for i in range(3)]
        gyr = [max(-GYRO_MAX, min(GYRO_MAX, c)) for c in gyr]
        clip = lambda v: (ctypes.c_int16 * 3)(*(max(-32768, min(32767, c)) for c in v))
        if self.lessons:
            LIB.practice_sample(self.lessons, clip(acc), clip(gyr), self.blind)
            return self
        if self.r:
            LIB.remote_sample(self.r, clip(acc), clip(gyr), self.blind)
            v = (ctypes.c_int * 7)()
            while LIB.t_take(self.r, v):
                self.done.append((self.t, ["click", "key", "scroll"][v[0]] if v[0] < 9 else "tick", *v[1:]))
            self.t += 1
            return self
        LIB.pointer_sample(self.p, clip(acc), clip(gyr), hold)
        kind = LIB.gesture_sample(self.g, self.p, clip(acc), self.blind)
        if kind:
            self.seen.append((KINDS[kind], self.t))
        self.t += 1
        return self

    def burst(self, g=0.8, seconds=0.12):
        """A made-up jolt of the hand: 18 Hz, dying away."""
        for i in range(round(seconds / DT)):
            v = g * math.exp(-i / 5) * math.sin(2 * math.pi * 18 * i * DT + 1)
            self.step(push=(v * 0.5, 0, v))
        return self

    def names(self): return [k for k, _ in self.seen if k not in ("onset", "reject")]

    def go(self, seconds, **k):
        for _ in range(round(seconds / DT)):
            self.step(**k)
        return self

    def __getattr__(self, name):
        return LIB.t_get(self.p, ["x", "y", "angle", "roll_speed", "arm_speed", "edge_x", "edge_y", "still"].index(name))

    @property
    def at(self): return self.x, self.y

    def aim(self, ago):
        x, y = ctypes.c_float(), ctypes.c_float()
        return (x.value, y.value) if LIB.pointer_aim(self.p, ago, ctypes.byref(x), ctypes.byref(y)) else None


POSES = [(left, pitch, roll) for left in (True, False) for pitch in (-20, 0, 40) for roll in (-60, 0, 60)]


class Direction(unittest.TestCase):
    def test_cursor_follows_the_arm_in_every_pose(self):
        for left, pitch, roll in POSES:
            with self.subTest(left=left, pitch=pitch, roll=roll):
                a = Arm(left, pitch, roll).go(0.5)
                x, y = a.at
                a.go(0.3, yaw=30).go(0.3)
                self.assertGreater(a.x - x, 150)
                self.assertLess(abs(a.y - y), 0.12 * (a.x - x))
                x, y = a.at
                a.go(0.3, pitch=30).go(0.3)
                self.assertLess(a.y - y, -250)
                self.assertLess(abs(a.x - x), 0.12 * (y - a.y))

    def test_turning_the_forearm_moves_nothing(self):
        for left, pitch, roll in POSES:
            with self.subTest(left=left, pitch=pitch, roll=roll):
                a = Arm(left, pitch, roll).go(0.5)
                x, y = a.at
                a.go(0.3, roll=200).go(0.3, roll=-200).go(0.3)
                self.assertLess(math.dist((x, y), a.at), 12)

    def test_palm_up_is_positive_on_both_wrists(self):
        for left, sign in ((True, -1), (False, 1)):
            a = Arm(left).go(0.5)
            low = a.thumb()[2]
            a.go(0.2, roll=sign * 200)
            self.assertGreater(a.thumb()[2], low + 0.4, "the simulated thumb must go up")
            self.assertGreater(a.roll_speed, 150)

    def test_angle_above_the_horizon(self):
        for left in (True, False):
            a = Arm(left, pitch=-10).go(0.5)
            self.assertAlmostEqual(a.angle, -10, delta=0.5)
            a.go(0.5, pitch=60)
            self.assertAlmostEqual(a.angle, 20, delta=1)


class Gain(unittest.TestCase):
    def test_forty_degrees_are_the_width(self):
        a = Arm().go(0.5)
        a.go(20 / 25, yaw=25)
        self.assertGreater(a.x, SCREEN_RIGHT - 120)

    def test_slow_is_finer(self):
        slow, fast = Arm().go(0.5), Arm().go(0.5)
        slow.go(2, yaw=3).go(0.5)
        fast.go(0.06, yaw=100).go(0.5)
        self.assertLess((slow.x - 960) * 2, fast.x - 960)

    def test_edge_keeps_the_push_and_turning_back_moves_at_once(self):
        a = Arm().go(0.5).go(1, yaw=60)
        self.assertEqual(a.x, SCREEN_RIGHT)
        self.assertGreater(a.edge_x, 3)
        self.assertLessEqual(a.edge_x, 15)
        a.go(0.05, yaw=-30)
        self.assertEqual(a.x, SCREEN_RIGHT, "a tremor doesn't leave a scrolling edge")
        a.go(0.15, yaw=-30)
        self.assertLess(a.x, SCREEN_RIGHT - 20)
        self.assertEqual(a.edge_x, 0)

    def test_a_light_touch_of_the_edge_is_left_at_once(self):
        a = Arm().go(0.5).go(1, yaw=23)
        self.assertEqual(a.x, SCREEN_RIGHT)
        self.assertLess(a.edge_x, 3)
        a.go(0.08, yaw=-30)
        self.assertLess(a.x, SCREEN_RIGHT - 10)


SCREEN_RIGHT = 1919


class Steady(unittest.TestCase):
    def test_tremor_is_almost_gone(self):
        a = Arm(noise=1).go(2)
        xs = []
        for i in range(500):
            s = 0.2 * 2 * math.pi * 9 * math.cos(2 * math.pi * 9 * i * DT)
            a.step(yaw=s, pitch=0.7 * s)
            xs.append(a.x)
        mean = sum(xs) / len(xs)
        self.assertLess(math.sqrt(sum((v - mean) ** 2 for v in xs) / len(xs)), 4)

    def test_resting_arm_does_not_drift(self):
        a = Arm(bias=(0.9, -1.0, 0.8), noise=1).go(6)
        x, y = a.at
        a.go(5)
        self.assertLess(math.dist((x, y), a.at), 10)  # A9 of the UX review
        self.assertGreater(a.still, 400)

    def test_a_slow_deliberate_movement_is_not_taken_for_bias(self):
        a = Arm().go(3).go(3, yaw=6)
        x = a.x
        a.go(1)
        self.assertGreater(x, 960 + 300)
        self.assertLess(abs(a.x - x), 15)

    def test_walking_stays_near(self):
        a = Arm(noise=1).go(1)
        far = 0
        for i in range(1000):
            t = i * DT
            a.step(yaw=8 * math.sin(2 * math.pi * t), pitch=15 * math.sin(4 * math.pi * t), push=(0, 0.1 * math.sin(2 * math.pi * t), 0.4 * math.sin(4 * math.pi * t)))
            far = max(far, math.dist(a.at, (960, 540)))
        self.assertLess(far, 220)

    def test_pushing_fakes_no_tilt(self):
        a = Arm().go(1)
        a.go(0.3, push=(0.8, 0, 0)).go(0.3, push=(-0.8, 0, 0))
        self.assertLess(math.dist(a.at, (960, 540)), 3)


class Aim(unittest.TestCase):
    def test_a_jolt_after_aiming_is_rewound(self):
        a = Arm(noise=1).go(1).go(0.3, yaw=20).go(0.4)
        x, y = a.at
        a.go(0.04, yaw=60, pitch=90)
        self.assertGreater(math.dist((x, y), a.at), 15)
        self.assertLess(math.dist((x, y), a.aim(3)), 15)  # A6 of the UX review, the median

    def test_while_moving_it_is_the_place_at_the_onset(self):
        a = Arm().go(1).go(0.3, yaw=60)
        x, y = a.at
        a.go(0.05, yaw=60)
        self.assertLess(math.dist((x, y), a.aim(5)), 1)

    def test_held_cursor_stays_and_goes_on_without_a_jump(self):
        a = Arm().go(1)
        a.go(0.5, yaw=80, hold=True)
        self.assertEqual(a.at, (960, 540))
        a.go(0.5)
        self.assertLess(math.dist(a.at, (960, 540)), 25)

    def test_no_history_no_aim(self):
        a = Arm().go(0.1)
        self.assertIsNone(a.aim(50))
        self.assertIsNone(a.aim(5000))


MODES = ["waiting", "pointing", "idle", "paused", "volume", "scrolling"]
BACK, PLAY, LOUDER, QUIETER, AGAIN = 1, 2, 3, 4, 10


class Dave(Arm):
    """An arm with the whole remote on it."""

    def __init__(self, left=True, playing=0, start=True, **k):
        super().__init__(left, noise=1, **k)
        self.r = LIB.t_remote(left)
        self.p = LIB.t_pointer(self.r)
        LIB.t_playing(self.r, playing)
        if start:  # from across the chest to the TV
            self.go(0.5).go(0.4, yaw=-100).go(0.6)

    @property
    def mode(self): return MODES[LIB.t_mode(self.r)]
    @property
    def leaves(self): return bool(LIB.t_leave(self.r))
    def aimed(self): return self.go(0.3, yaw=25).go(0.5)
    def quick_turn(self):
        s = -1 if self.left else 1
        return self.go(0.25, roll=s * 360).go(0.25, roll=-s * 360)
    def did(self, kind=None): return [d[1:] for d in self.done if d[1] != "tick" and kind in (None, d[1])]
    def keys(self): return [d[-1] for d in self.did("key") if d[-1] != AGAIN]
    def ticks(self): return [d[2] for d in self.done if d[1] == "tick"]


class Remote(unittest.TestCase):
    """The states and rules of the UX review (U1 to U7), with made-up movements."""

    def test_starts_after_the_swing_to_the_tv(self):
        a = Dave(start=False).go(1)
        self.assertEqual(a.mode, "waiting")
        a.go(0.4, yaw=100)
        self.assertEqual(a.mode, "waiting")
        a.go(0.5)
        self.assertEqual(a.mode, "pointing")
        self.assertLess(math.dist(a.at, (960, 540)), 5)

    def test_starts_without_a_swing_too(self):
        self.assertEqual(Dave(start=False).go(2.6).mode, "pointing")

    def test_a_click_goes_where_he_aimed(self):
        a = Dave().aimed()
        x, y = a.at
        a.burst().go(0.6)
        (_, cx, cy, _, _, ago, _), = a.did()
        self.assertLess(math.dist((x, y), (cx, cy)), 15)
        self.assertLess(ago, 250)
        self.assertLess(math.dist((x, y), a.at), 25)

    def test_before_the_arm_has_aimed_the_tv_is_told_so(self):
        a = Dave().burst().go(0.6)
        self.assertEqual(len(a.did("click")), 1)
        self.assertFalse(LIB.t_moved(a.r))
        self.assertTrue(LIB.t_moved(a.aimed().r))

    def test_without_the_tv_nothing_begins_and_the_app_closes(self):
        """W1: a new attempt fails every 3 s; that must not keep the app open."""
        for begun in (False, True):
            with self.subTest(begun=begun):
                a = Dave(start=begun)
                LIB.remote_link(a.r, False)
                for i in range(59):
                    self.assertFalse(a.leaves)
                    a.go(1, pitch=30).go(1, pitch=-30).go(1)
                    self.assertEqual(a.mode, "paused" if begun else "waiting")
                    LIB.remote_link(a.r, False)
                self.assertEqual(a.did(), [])
                self.assertTrue(a.go(6).leaves)

    def test_begins_in_the_middle_when_the_tv_is_ready(self):
        a = Dave(start=False)
        LIB.remote_link(a.r, False)
        a.go(0.5).go(0.4, yaw=100).go(1).go(0.3, yaw=20, pitch=20)
        self.assertEqual((a.mode, a.ticks()), ("waiting", []))
        LIB.remote_link(a.r, True)
        a.go(0.5)
        self.assertEqual((a.mode, a.ticks()), ("pointing", [1]))
        self.assertLess(math.dist(a.at, (960, 540)), 5)

    def test_after_a_break_the_arm_has_to_be_raised(self):
        a = Dave().aimed()
        LIB.remote_link(a.r, False)
        LIB.remote_link(a.r, True)
        a.burst().go(3)
        self.assertEqual((a.mode, a.did()), ("paused", []))
        self.assertEqual(a.go(0.25, pitch=-140).go(1).go(0.25, pitch=140).go(0.5).mode, "pointing")

    def test_an_arm_put_down_past_an_edge_stops_scrolling(self):
        for way in ({"yaw": -40}, {"yaw": 40}, {"pitch": 35}, {"pitch": -20}):  # degrees a second
            with self.subTest(way=way):
                a = Dave().aimed().go(1, **way).go(2)
                self.assertEqual(a.mode, "scrolling")
                a.go(16)
                self.assertNotIn(a.mode, ("scrolling", "paused"))
                n = len(a.did("scroll"))
                a.go(10)
                self.assertEqual((a.mode, len(a.did("scroll"))), ("idle", n), "nothing goes on by itself")
                a.go(0.5, yaw=-12 if way.get("yaw", 0) > 0 else 12)
                self.assertEqual(a.mode, "pointing", "a small movement is enough")

    def test_click_and_back_feel_different(self):
        a = Dave().aimed()
        a.done.clear()
        self.assertEqual(a.burst().go(1).ticks(), [1])
        a.done.clear()
        self.assertEqual(a.quick_turn().go(1).ticks(), [2])

    def test_careful_aiming_never_pauses(self):
        a = Dave().aimed()
        for _ in range(500):
            a.step()
            self.assertIn(a.mode, ("pointing", "idle"))
        self.assertNotEqual(a.mode, "paused")

    def test_arm_down_pauses_and_nothing_counts_until_it_is_raised(self):
        a = Dave().aimed().go(0.25, pitch=-140)
        t = a.t
        while a.mode != "paused" and a.t < t + 300:
            a.step()
        self.assertLess(a.t - t, 70)
        a.go(1).burst().go(1).quick_turn().go(1).go(0.3, yaw=100).go(1)
        self.assertEqual((a.mode, a.did()), ("paused", []))
        a.go(0.25, pitch=140).go(0.5)
        self.assertEqual(a.mode, "pointing")
        self.assertLess(math.dist(a.at, (960, 540)), 5)

    def test_idle_shows_the_arrow_first(self):
        a = Dave().aimed().go(5)
        self.assertEqual(a.mode, "idle")
        a.burst().go(0.6)
        self.assertEqual((a.mode, a.did()), ("pointing", []))
        a.burst().go(0.6)
        self.assertEqual(len(a.did("click")), 1)

    def test_a_forearm_left_lying_ends_paused_and_then_leaves(self):
        a = Dave().aimed().go(36)
        self.assertEqual(a.mode, "paused")
        a.go(170)
        self.assertFalse(a.leaves)
        self.assertTrue(a.go(12).leaves)

    def test_back(self):
        for left in (True, False):
            with self.subTest(left=left):
                a = Dave(left).aimed()
                x, y = a.at
                a.quick_turn().go(1)
                self.assertEqual((a.keys(), len(a.did())), ([BACK], 1))
                self.assertLess(math.dist((x, y), a.at), 25)

    def test_one_flick_is_back_at_once_unless_a_film_plays(self):
        def hidden(a): return a.aimed().go(6)
        def resting(a): return a.aimed().go(3)
        def not_aimed(a): return a
        def after_a_movement(a): return a.aimed().go(0.3, yaw=-60).go(0.2)
        def after_a_click(a): return a.aimed().burst().go(1)
        for left in (True, False):
            for playing in (0, 2, 3):  # none, paused, not known
                for before in (hidden, resting, not_aimed, after_a_movement, after_a_click):
                    with self.subTest(left=left, playing=playing, before=before.__name__):
                        a = before(Dave(left, playing=playing))
                        a.done.clear()
                        a.quick_turn().go(1)
                        self.assertEqual([d[-1] for d in a.did("key")], [BACK])
            for before in (hidden, resting, after_a_movement):
                with self.subTest(left=left, playing=1, before=before.__name__):
                    a = before(Dave(left, playing=1))
                    a.done.clear()
                    a.quick_turn().go(1)
                    self.assertEqual([d[-1] for d in a.did("key")], [AGAIN])
                    a.quick_turn().go(1)
                    self.assertEqual([d[-1] for d in a.did("key")], [AGAIN, BACK])

    def test_a_flick_soon_after_a_quick_raise_counts(self):
        for speed in (140, 200, 280):
            for wait in (0, 0.1, 0.3, 0.6):
                with self.subTest(speed=speed, wait=wait):
                    a = Dave().aimed().go(70 / speed, pitch=-speed).go(1).go(70 / speed, pitch=speed)
                    while a.mode != "pointing": a.step()
                    a.done.clear()
                    a.go(wait).quick_turn().go(0.5)
                    self.assertEqual(a.keys(), [BACK])

    def test_without_an_arrow_a_burst_is_ok_aimed_or_not(self):
        for playing in (0, 1, 3):
            for before in (lambda a: a, lambda a: a.aimed(), lambda a: a.aimed().go(7)):
                a = before(Dave(playing=playing))
                LIB.t_keys(a.r, True)
                a.done.clear()
                a.burst().go(1)
                self.assertEqual((len(a.did("click")), a.did("key")), (1, []))

    def test_without_an_arrow_a_paused_pointer_clicks_nothing(self):
        a = Dave().aimed().go(0.25, pitch=-280).go(1)
        LIB.t_keys(a.r, True)
        a.done.clear()
        a.burst().go(1)
        self.assertEqual(a.did(), [])

    def test_a_flick_while_scrolling_is_back_too(self):
        a = Dave().aimed().go(0.8, pitch=-28).go(0.6)
        self.assertEqual(a.mode, "scrolling")
        a.quick_turn().go(0.3)
        self.assertEqual(a.keys(), [BACK])

    def test_a_turn_amid_talking_hands_is_no_flick(self):
        a = Dave().aimed()
        a.done.clear()
        a.go(0.2, yaw=200).go(0.2, yaw=-200).go(0.05).quick_turn().burst().go(1)
        self.assertEqual(a.did("key") + a.did("click"), [], "neither Back nor, from the hand's stop, a click")
        a.go(1).quick_turn().go(1)
        self.assertEqual(a.keys(), [BACK])

    def test_a_click_ends_the_question(self):
        a = Dave(playing=1).aimed().quick_turn().go(0.8).burst().go(0.9).quick_turn().go(0.6)
        self.assertEqual([d[-1] for d in a.did("key")], [AGAIN, AGAIN])

    def test_time_for_the_second_turn(self):
        for wait, keys in ((1.6, [BACK]), (3.2, [])):
            with self.subTest(wait=wait):
                a = Dave(playing=1).quick_turn().go(wait).quick_turn().go(0.6)
                self.assertEqual(a.keys(), keys)

    def test_volume_only_after_aiming_and_the_arrow_goes_on(self):
        a = Dave().go(0.25, roll=-360).go(1.2)
        self.assertNotEqual(a.mode, "volume")
        x = a.x
        a.go(0.4, yaw=25)
        self.assertGreater(a.x - x, 200)

    def test_a_film_takes_two_turns_and_a_burst_is_play_pause(self):
        a = Dave(playing=1).quick_turn().go(2.5)
        self.assertEqual([d[-1] for d in a.did()], [AGAIN], "the TV says that it takes another one")
        a.quick_turn().go(0.8).quick_turn().go(0.8)
        self.assertEqual(a.keys(), [BACK])
        a = Dave(playing=1).burst().go(5).burst().go(1)
        self.assertEqual((a.keys(), len(a.did())), ([PLAY, PLAY], 2))

    def test_skip_intro_can_be_clicked(self):
        a = Dave(playing=1).aimed().burst().go(0.6)
        self.assertEqual([d[0] for d in a.did()], ["click"])

    def test_raised_with_the_palm_turned_it_points_at_once(self):
        """From the lap or the chest the forearm turns on its way up: that is no palm turned up and held."""
        for left in (True, False):
            for roll in (-90, 90):
                with self.subTest(left=left, roll=roll):
                    a = Dave(left).go(0.25, pitch=-160).go(1)
                    self.assertEqual(a.mode, "paused")
                    a.go(0.4, pitch=100, roll=roll / 0.4).go(0.6)
                    self.assertEqual(a.mode, "pointing")
                    x = a.x
                    a.go(0.4, yaw=25)
                    self.assertGreater(a.x - x, 200)
                    self.assertEqual(a.did("key"), [])

    def test_volume(self):
        for left in (True, False):
            with self.subTest(left=left):
                s = -1 if left else 1
                a = Dave(left).aimed().go(0.25, roll=s * 360).go(1)
                self.assertEqual(a.mode, "volume")
                a.go(1.5, pitch=9)
                self.assertEqual(a.keys(), [LOUDER] * 3)
                a.go(2, pitch=-9)
                self.assertEqual(set(a.keys()[3:]), {QUIETER})
                n = len(a.did())
                a.go(0.25, roll=-s * 360).go(1)
                self.assertEqual((a.mode, len(a.did())), ("pointing", n))

    def test_volume_ends_when_the_arm_gets_steep(self):
        for left in (True, False):
            for up in (-1, 1):
                with self.subTest(left=left, up=up):
                    s = -1 if left else 1
                    a = Dave(left).aimed().go(0.25, roll=s * 360).go(1)
                    self.assertEqual(a.mode, "volume")
                    a.go(0.4, pitch=up * 85 / 0.4).go(0.3).go(0.25, roll=-s * 360).go(9)
                    self.assertLessEqual(len(a.did("key")), 5)
                    self.assertNotEqual(a.mode, "volume")

    def test_volume_lasts_as_long_as_it_is_used(self):
        a = Dave().aimed().go(0.25, roll=-240).go(1)  # 60 degrees only
        for i in range(8):
            self.assertEqual(a.mode, "volume", i)
            a.go(2, pitch=-6 if i % 2 else 6)

    def test_a_held_palm_ends_scrolling(self):
        a = Dave().go(0.7, yaw=45).go(0.5)
        self.assertEqual(a.mode, "scrolling")
        a.go(0.25, roll=-360).go(1.2)
        n = len(a.did("scroll"))
        a.go(2)
        self.assertEqual((a.mode == "scrolling", len(a.did("scroll"))), (False, n))

    def swing(self, a, degrees, seconds, radius):
        """The wrist sits on a lever: its sideways acceleration looks like a roll to the accelerometer."""
        n = round(seconds / DT)
        at = lambda s: degrees * (10 * s**3 - 15 * s**4 + 6 * s**5)
        for i in range(n):
            s = (i + 0.5) / n
            g = math.radians(degrees / seconds**2 * (60 * s - 180 * s**2 + 120 * s**3)) * radius / 9.81
            y = math.radians(a.yaw)
            a.step(yaw=(at((i + 1) / n) - at(i / n)) / DT, push=(g * math.cos(y), -g * math.sin(y), 0))
        return a

    def test_a_quick_sideways_swing_is_no_key(self):
        for left in (True, False):
            for degrees in (-40, -30, -25, -20, 20, 25, 30, 40):
                for seconds, radius in ((0.25, 0.4), (0.25, 0.6), (0.3, 0.6), (0.35, 0.6), (0.4, 0.6)):
                    for back in (False, True):
                        with self.subTest(left=left, degrees=degrees, seconds=seconds, radius=radius, back=back):
                            a = self.swing(Dave(left).go(1), degrees, seconds, radius)
                            if back: self.swing(a, -degrees, seconds, radius)
                            a.go(1.5)
                            self.assertEqual((a.did("key"), a.mode == "volume"), ([], False))

    def test_scrolling_at_the_edge(self):
        a = Dave().go(0.7, yaw=45).go(0.5)
        self.assertEqual(a.mode, "scrolling")
        a.go(1)
        scrolls = a.did("scroll")
        self.assertGreater(len(scrolls), 9)
        self.assertTrue(all(d[3] > 0 and d[4] == 0 for d in scrolls))
        a.burst().go(0.05)
        self.assertEqual(a.did("click"), [])
        a = Dave().go(0.7, yaw=45).go(0.5).go(0.2, yaw=-30)
        n = len(a.did("scroll"))
        a.go(1)
        self.assertEqual((a.mode, len(a.did("scroll"))), ("pointing", n))
        self.assertLess(a.x, SCREEN_RIGHT)

    def test_a_big_swing_recentres(self):
        a = Dave().go(0.8, yaw=90).go(0.5)
        self.assertEqual(a.mode, "pointing")
        self.assertLess(math.dist(a.at, (960, 540)), 5)

    def test_random_movement_keeps_the_rules(self):
        """Whatever the arm does: the cursor stays on the screen, and paused means nothing happens."""
        for seed in range(6):
            rnd = random.Random(seed)
            a = Dave(rnd.random() < 0.5, playing=rnd.randrange(4))
            for _ in range(150):
                before, n = a.mode, len(a.did())
                k = dict(yaw=rnd.gauss(0, 60), pitch=rnd.gauss(0, 50), roll=rnd.gauss(0, 120))
                (a.burst if rnd.random() < 0.2 else lambda: a.go(rnd.random(), **k))()
                self.assertTrue(0 <= a.x <= 1919 and 0 <= a.y <= 1079)
                if before == a.mode == "paused":
                    self.assertEqual(len(a.did()), n)


class Practice(unittest.TestCase):
    def learner(self, left=True, stored=None):
        a = Arm(left, pitch=-90, noise=1)
        a.lessons = LIB.t_practice(left if stored is None else stored)
        return a

    def aimed(self, a):
        return a.go(1.2).go(0.5, pitch=180).go(0.6).go(0.5, yaw=-22, pitch=-13).go(0.5).go(1, yaw=22, pitch=13).go(0.5)

    def flick(self, a):
        s = -1 if a.left else 1
        return a.go(0.25, roll=s * 360).go(0.25, roll=-s * 360).go(1)

    def test_all_lessons_and_the_wrist_is_found_whatever_was_stored(self):
        for left in (True, False):
            for stored in (True, False):
                with self.subTest(left=left, stored=stored):
                    a = self.learner(left, stored).go(0.5)
                    self.assertEqual(LIB.t_lesson(a.lessons), 0)
                    a.go(0.7)
                    self.assertEqual((LIB.t_lesson(a.lessons), bool(LIB.t_left(a.lessons))), (10, left))
                    a.go(0.5, pitch=180).go(0.6)
                    self.assertEqual(LIB.t_lesson(a.lessons), 10)
                    a.go(0.5, yaw=-22, pitch=-13).go(0.5)
                    self.assertEqual(LIB.t_lesson(a.lessons), 11)
                    a.go(1, yaw=22, pitch=13).go(0.5)
                    for n in (20, 21, 22):
                        self.assertEqual(LIB.t_lesson(a.lessons), n)
                        a.burst().go(1)
                    for n in (30, 31):
                        self.assertEqual(LIB.t_lesson(a.lessons), n)
                        self.assertFalse(LIB.t_over(a.lessons))
                        self.flick(a)
                    self.assertTrue(LIB.t_over(a.lessons))

    def test_three_misses_bring_a_hint_and_a_hit_takes_it_away(self):
        a = self.aimed(self.learner())
        for i in range(3):
            self.assertEqual((LIB.t_lesson(a.lessons), LIB.t_hint(a.lessons)), (20, 0))
            self.flick(a)
        self.assertTrue(LIB.t_hint(a.lessons))
        a.burst().go(1)
        self.assertFalse(LIB.t_hint(a.lessons))

    def test_a_palm_that_stays_up_does_not_deafen_the_lesson(self):
        a = self.aimed(self.learner())
        a.go(0.25, roll=(-1 if a.left else 1) * 360).go(2)
        for _ in range(3): a.burst().go(1)
        self.assertEqual(LIB.t_lesson(a.lessons), 30)

    def test_a_lesson_never_ends_by_time_and_the_tip_comes_and_goes(self):
        a = self.aimed(self.learner())
        a.go(10)
        self.assertFalse(LIB.t_hint(a.lessons))
        a.go(4)
        self.assertTrue(LIB.t_hint(a.lessons))
        a.go(12)
        self.assertFalse(LIB.t_hint(a.lessons))
        a.go(300)
        self.assertEqual(LIB.t_lesson(a.lessons), 20)


class Gestures(unittest.TestCase):
    """The rules between the gestures. How a real hand looks only the wearer's recording can tell."""

    def test_a_jolt_is_one_click_and_the_way_back_none(self):
        a = Arm(noise=1).go(1).burst().go(0.25).burst(0.5).go(1)
        self.assertEqual(a.names(), ["click"])
        start = 100
        self.assertLess(a.seen[-1][1] - start, 25, "decided within 250 ms")
        a.burst().go(0.5)
        self.assertEqual(a.names(), ["click", "click"])

    def test_the_stop_after_a_turn_amid_talking_hands_is_no_click(self):
        for pause in (0, 0.1, 0.2, 0.3):
            with self.subTest(pause=pause):
                a = Arm(noise=1).go(1)
                for _ in range(2): a.go(0.2, yaw=250).go(0.2, yaw=-250)
                a.go(0.25, roll=-360).go(0.25, roll=360).go(pause).burst().go(0.5)
                self.assertEqual([n for n in a.names() if n in ("click", "turn")], [])

    def test_no_click_while_the_arm_swings_or_the_motor_runs(self):
        a = Arm(noise=1).go(1).go(0.2, yaw=60)
        for i in range(12):
            a.step(yaw=60, push=(0, 0, 0.8 * math.sin(2 * math.pi * 18 * i * DT + 1)))
        self.assertEqual(a.go(0.5, yaw=60).names(), [])
        a = Arm(noise=1).go(1)
        a.blind = True
        a.burst()
        a.blind = False
        self.assertEqual(a.go(1).names(), [])

    def test_quick_turn_on_both_wrists_even_with_a_jolt(self):
        for left, sign in ((True, -1), (False, 1)):
            for jolt in (0, 0.8):
                with self.subTest(left=left, jolt=jolt):
                    a = Arm(left, noise=1).go(1)
                    for i in range(50):
                        a.step(roll=sign * (360 if i < 25 else -360), push=(0, 0, jolt * math.exp(-i / 5) * math.sin(2 * math.pi * 18 * i * DT + 1)))
                    self.assertEqual(a.go(1).names(), ["turn"])

    def test_turning_the_other_way_or_slowly_is_nothing(self):
        self.assertEqual(Arm(noise=1).go(1).go(0.25, roll=360).go(0.25, roll=-360).go(1).names(), [])
        self.assertEqual(Arm(noise=1).go(1).go(1, roll=-60).go(1, roll=60).go(1).names().count("turn"), 0)

    def test_turn_and_hold(self):
        a = Arm(noise=1).go(1).go(0.25, roll=-360).go(1)
        self.assertEqual(a.names(), ["held"])
        a.go(0.25, roll=360).go(1.5)
        self.assertEqual(a.names(), ["held", "end"])
        self.assertEqual(a.burst().go(0.5).names()[2:], ["click"])

    def test_a_turn_is_either_quick_or_held(self):
        for pause in (0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1.2):
            with self.subTest(pause=pause):
                a = Arm(noise=1).go(1).go(0.25, roll=-360).go(pause).go(0.25, roll=360).go(1)
                # In between there may be nothing, but never the wrong one or both
                may = [["turn"]] if pause < 0.45 else [["held", "end"]] if pause > 0.75 else [["turn"], [], ["held", "end"]]
                self.assertIn(a.names(), may)

    def test_turns_faster_than_the_gyroscope_can_show_leave_no_trace(self):
        """The wearer's recording: the first quick turn left the detector deaf for good, its roll was summed from the gyroscope."""
        a = Arm(noise=1).go(1)
        for i in range(12):
            a.go(0.1, roll=-900).go(0.25).go(0.18, roll=500).go(1.5)
        self.assertEqual(a.names(), ["turn"] * 12)
        self.assertEqual(a.burst().go(1).names()[12:], ["click"])

    def test_no_click_while_the_arm_sweeps_or_twists(self):
        for move in ({"yaw": 60}, {"roll": 250}):
            with self.subTest(move=move):
                a = Arm(noise=1).go(1)
                for i in range(20):
                    v = 0.8 * math.exp(-i / 5) * math.sin(2 * math.pi * 18 * i * DT + 1)
                    a.step(push=(v * 0.5, 0, v), **move)
                self.assertNotIn("click", a.go(1).names())

    def test_a_turn_while_the_arm_sweeps_is_none(self):
        a = Arm(noise=1).go(1).go(0.25, roll=-360, yaw=150).go(0.25, roll=360, yaw=150).go(1)
        self.assertNotIn("turn", a.names())

    def test_palm_down_and_back_is_nothing(self):
        for degrees, pause in ((80, 0.2), (60, 0.5), (80, 0.5)):
            with self.subTest(degrees=degrees, pause=pause):
                a = Arm(noise=1).go(1).go(0.25, roll=degrees * 4).go(pause).go(0.25, roll=-degrees * 4).go(2)
                self.assertEqual(a.names(), [])

    def test_another_posture_is_taken_over(self):
        a = Arm(noise=1).go(1).go(1, roll=80).go(3)
        self.assertEqual(a.burst().go(1).names(), ["click"], "palm further down")
        for left in (True, False):
            with self.subTest(left=left):
                a = Dave(left).aimed().go(1, roll=-80 if left else 80).go(1)
                self.assertEqual(a.mode, "volume")
                a.go(6)
                self.assertNotEqual(a.mode, "volume")
                n, x = len(a.did()), a.x
                a.go(0.4, yaw=25).go(0.4)
                self.assertGreater(a.x - x, 200, "the arrow is not stuck")
                a.burst().go(1)
                self.assertEqual([d[0] for d in a.did()[n:]], ["click"])

    def test_tremor_aiming_and_walking_click_nothing(self):
        a = Arm(noise=1).go(1)
        for i in range(6000):
            t = i * DT
            s = 0.2 * 2 * math.pi * 9 * math.cos(2 * math.pi * 9 * t)
            a.step(yaw=s + 25 * math.sin(t), pitch=0.7 * s + 15 * math.sin(1.7 * t))
        for i in range(3000):
            t = i * DT
            a.step(yaw=8 * math.sin(2 * math.pi * t), pitch=15 * math.sin(4 * math.pi * t), push=(0, 0.1 * math.sin(2 * math.pi * t), 0.4 * math.sin(4 * math.pi * t)))
        self.assertEqual(a.names(), [])


if __name__ == "__main__":
    unittest.main()
