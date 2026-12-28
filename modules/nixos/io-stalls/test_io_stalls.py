# Attribution in ./io_stalls.py (argument 1), run by ./test.nix.
import importlib.util
import sys
import unittest

spec = importlib.util.spec_from_file_location("io_stalls", sys.argv.pop(1))
io = importlib.util.module_from_spec(spec)
spec.loader.exec_module(io)


class Used(unittest.TestCase):
    def test_growth_new_and_reused_pids(self):
        before = {"5": ("a", 100, 100, "1"), "6": ("a", 900, 900, "1")}
        after = {"5": ("a", 150, 400, "1"), "6": ("b", 10, 20, "1"), "7": ("c", 0, 70, "1")}
        self.assertEqual(dict(io.used(before, after)), {"a": [50, 300], "b": [10, 20], "c": [0, 70]})

    def test_ended_children_are_not_charged_to_their_parent(self):
        # 8 wrote 1000 long ago and 5 now; 9, its child, 200 long ago.
        before = {"1": ("init", 0, 10, "0"), "8": ("a", 0, 1000, "1"), "9": ("a", 0, 200, "8")}
        after = {"1": ("init", 0, 10 + 1005 + 200, "0")}
        self.assertEqual(dict(io.used(before, after)), {"init": [0, 5]})


class Window(unittest.TestCase):
    def test_a_record_covers_the_time_before_the_hang(self):
        now = [0.0]
        io.time.monotonic = lambda: now[0]
        starts = []

        class Fake(io.Recorder):
            def sample(self):
                return now[0], {}, {}

            def evidence(self):
                return {}

            def finish(self, start, seconds):
                starts.append(start - self.bases[0][0])
                super().finish(start, seconds)

        r = Fake("/proc", 5, "")
        hang = None
        for second in range(1, 400):
            now[0] = float(second)
            if second % 40 == 7:
                hang = now[0]
            if hang is not None and second % 40 == 20:
                r.tick(None, [(hang, now[0] - hang)])
                hang = None
            else:
                r.tick(hang, [])
        self.assertGreater(len(starts), 8)
        self.assertGreaterEqual(min(starts), 5, starts)


    def test_the_next_hang_is_not_blamed_on_the_last_ones_writer(self):
        now = [0.0]
        io.time.monotonic = lambda: now[0]
        io.disks = lambda proc: {}

        class Fake(io.Recorder):
            def sample(self):
                t = now[0]
                a = int(1e9 * max(0, min(t, 50) - 30))
                b = int(1e8 * max(0, t - 54))
                return t, {"1": ("a", 0, a, "0"), "2": ("b", 0, b, "0")}, {}

            def evidence(self):
                return {}

        r = Fake("/proc", 5, "")
        writers = []
        for second in range(1, 70):
            now[0] = float(second)
            since = 30.0 if 30 <= second < 50 else 55.0 if 55 <= second < 65 else None
            done = {50: [(30.0, 20.0)], 65: [(55.0, 10.0)]}.get(second, [])
            r.tick(since, done)
            if done:
                writers.append(list(r.last["writers_mb_s"]))
        self.assertEqual(writers, [["a"], ["b"]])

        # Two that end within one tick: both have a window.
        now[0] = 100.0
        r.tick(None, [(80.0, 9.0), (92.0, 7.0)])
        self.assertGreater(r.last["over_s"], 20)


class Read(unittest.TestCase):
    def test_owner(self):
        self.assertEqual(io.owner("0::/system.slice/container@asof.service/payload/system.slice/x.service\n"), "container@asof")
        self.assertEqual(io.owner("0::/user.slice/user-1005.slice/user@1005.service/app.slice/x.service\n"), "user-1005")
        self.assertEqual(io.owner("0::/system.slice/nix-daemon.service\n"), "nix-daemon.service")
        self.assertEqual(io.owner("0::/\n"), "kernel")


unittest.main()
