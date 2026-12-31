"""Unit tests of the systemd-boot installer with ./boot-entries.patch, run
while it is built (./boot-counting.nix): boot_entries_test.py <installer>.
A fake ESP and fake generations; no nix, bootctl or EFI variables."""
import errno
import hashlib
import importlib.machinery
import importlib.util
import re
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

INSTALLER = sys.argv.pop(1)
DAY = 86400


def load():
    loader = importlib.machinery.SourceFileLoader("builder", INSTALLER)
    spec = importlib.util.spec_from_loader("builder", loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["builder"] = mod
    loader.exec_module(mod)
    return mod


class Entries(unittest.TestCase):
    def setUp(self):
        self.b = b = load()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        d = Path(tmp.name)
        self.store = d / "store"
        self.entries = d / "boot/loader/entries"
        self.efi = d / "efivars"
        for p in (self.store, self.entries, self.efi, d / "boot/EFI/nixos"):
            p.mkdir(parents=True)
        b.BOOT_MOUNT_POINT = d / "boot"
        b.STORE_DIR = str(self.store)
        b.EFIVARS = self.efi
        b.BOOT_COUNTING = True
        b.BOOT_COUNTING_TRIES = "2"
        self.ctime = {}
        test = self

        class Dir:
            def __init__(self, profile, generation, specialisation):
                self.key = generation, specialisation

            def stat(self):
                return types.SimpleNamespace(st_ctime=test.ctime[self.key])

        b.system_dir = Dir

    def spec(self, system, special=()):
        for f in (f"k-{system}", f"i-{system}", system):
            (self.store / f).mkdir(exist_ok=True)
        for f in (f"k-{system}/kernel", f"i-{system}/initrd", f"{system}/init"):
            (self.store / f).write_text(f)
        return self.b.BootSpec(
            init=self.store / system / "init", initrd=self.store / f"i-{system}/initrd",
            extraInitrdPaths=[], kernel=self.store / f"k-{system}/kernel", kernelParams=["quiet"],
            label="L", system="x", toplevel=self.store / system,
            specialisations={s: self.spec(f"{system}-{s}") for s in special}, sortKey="nixos")

    def install(self, gens):
        """{generation: bootspec}; returns {(generation, specialisation): id}."""
        files, ids = [], {}
        for gen, spec in gens.items():
            for s in (None, *spec.specialisations):
                self.ctime.setdefault((gen, s), 100 * DAY)
                new, ids[gen, s] = self.b.boot_file(None, gen, s, "m", spec)
                files += new
        self.b.garbage_collect(files)
        self.b.write_boot_files(files, set())
        return ids

    def names(self):
        return sorted(p.name for p in self.entries.iterdir())

    def rename(self, entry_id, counter):
        old = [n for n in self.names() if n.startswith(entry_id.removesuffix(".conf"))]
        self.assertEqual(len(old), 1)
        new = entry_id.removesuffix(".conf") + counter + ".conf"
        (self.entries / old[0]).rename(self.entries / new)
        return new

    def efivar(self, name, value):
        (self.efi / f"{name}-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f").write_bytes(
            b"\7\0\0\0" + (value + "\0").encode("utf-16-le"))

    def move_ctimes(self):
        for k in self.ctime:
            self.ctime[k] += 3 * DAY

    def test_date_change_keeps_name_and_counter(self):
        gens = {n: self.spec(f"s{n}") for n in (1, 2, 3, 4)}
        ids = self.install(gens)
        for gen, counter in ((1, ""), (2, "+1-1"), (3, "+0-2")):
            self.rename(ids[gen, None], counter)
        before = self.names()
        self.move_ctimes()
        self.assertEqual(self.install(gens), ids)
        self.assertEqual(self.names(), before)
        for n in before:
            text = (self.entries / n).read_bytes()
            self.assertEqual(hashlib.sha256(text).hexdigest(), re.match("nixos-([0-9a-f]+)", n)[1])

    def test_no_collisions(self):
        # one system in two generations, each with specialisations
        spec = self.spec("s", ("a", "b"))
        gens = {1: spec, 2: spec}
        ids = self.install(gens)
        self.assertEqual(len(set(ids.values())), 6)
        self.rename(ids[1, "a"], "")
        before = self.names()
        self.move_ctimes()
        self.assertEqual(self.install(gens), ids)
        self.assertEqual(self.names(), before)
        self.assertEqual([n for n in before if "+" not in n], [ids[1, "a"]])

    def test_other_system_is_a_new_entry(self):
        ids = self.install({1: self.spec("s")})
        self.rename(ids[1, None], "")
        new = self.install({1: self.spec("t")})
        self.assertNotEqual(new, ids)
        self.assertEqual(self.names(), [new[1, None].replace(".conf", "+2.conf")])

    def test_blessed_twin_wins(self):
        gens = {1: self.spec("s")}
        good = self.install(gens)[1, None]
        text = (self.entries / self.rename(good, "")).read_bytes()
        twin = re.sub(rb"built on [0-9-]+", b"built on 2001-01-01", text)
        (self.entries / f"nixos-{hashlib.sha256(twin).hexdigest()}+1-1.conf").write_bytes(twin)
        self.assertEqual(self.install(gens)[1, None], good)
        self.assertEqual(self.names(), [good])

    def test_damaged_entry_is_replaced(self):
        gens = {1: self.spec("s")}
        good = self.install(gens)[1, None]
        (self.entries / self.rename(good, "")).write_text("")
        self.install(gens)
        self.assertEqual(self.names(), [good.replace(".conf", "+2.conf")])

    def test_damaged_entry_under_the_name_to_write_is_repaired(self):
        gens = {1: self.spec("s")}
        name = self.install(gens)[1, None].replace(".conf", "+2.conf")
        good = (self.entries / name).read_bytes()
        for damaged in (b"", good[:40], b"\xff\0" * 50):
            (self.entries / name).write_bytes(damaged)
            self.install(gens)
            self.assertEqual(self.names(), [name])
            self.assertEqual((self.entries / name).read_bytes(), good)

    def test_intact_entry_is_not_written_again(self):
        gens = {1: self.spec("s")}
        self.install(gens)
        inode = (self.entries / self.names()[0]).stat().st_ino
        self.install(gens)
        self.assertEqual((self.entries / self.names()[0]).stat().st_ino, inode)

    def test_blessed_while_installing(self):
        gens = {1: self.spec("s")}
        good = self.install(gens)[1, None]
        files, _ = self.b.boot_file(None, 1, None, "m", gens[1])
        self.rename(good, "")
        self.b.garbage_collect(files)
        self.b.write_boot_files(files, set())
        self.assertEqual(self.names(), [good])

    def test_running_and_default_entry_outlive_their_generation(self):
        gens = {n: self.spec(f"s{n}") for n in (1, 2, 3, 4)}
        ids = self.install(gens)
        for n in (1, 2, 3):
            self.rename(ids[n, None], "")
        self.efivar("LoaderEntrySelected", ids[1, None])
        self.efivar("LoaderEntryDefault", ids[2, None])
        self.install({4: gens[4]})
        self.assertEqual(self.names(), sorted([ids[1, None], ids[2, None], ids[4, None].replace(".conf", "+2.conf")]))
        kernels = " ".join(p.name for p in (self.b.BOOT_MOUNT_POINT / "EFI/nixos").iterdir())
        for n, kept in ((1, True), (2, True), (3, False)):
            self.assertEqual(f"k-s{n}-" in kernels and f"i-s{n}-" in kernels, kept, kernels)
        # its system is gone from the store: it can't boot, so it goes
        (self.store / "s1/init").unlink()
        self.install({4: gens[4]})
        self.assertNotIn(ids[1, None], self.names())

    def unreadable(self, *names):
        """Reading these fails with EIO."""
        read = Path.read_bytes

        def read_bytes(path):
            if path.name in names:
                raise OSError(errno.EIO, "Input/output error", str(path))
            return read(path)

        p = mock.patch.object(Path, "read_bytes", read_bytes)
        p.start()
        self.addCleanup(p.stop)

    def test_unreadable_other_entry_does_not_stop_the_install(self):
        gens = {1: self.spec("s1"), 2: self.spec("s2")}
        ids = self.install(gens)
        bad = self.rename(ids[1, None], "")
        good = self.rename(ids[2, None], "")
        self.unreadable(bad)
        self.move_ctimes()
        new = self.install(gens)
        # no match for its own generation, which gets a readable entry
        self.assertNotEqual(new[1, None], ids[1, None])
        self.assertEqual(self.names(), sorted([good, new[1, None].replace(".conf", "+2.conf")]))

    def test_entry_that_cannot_be_removed_does_not_stop_the_install(self):
        ids = self.install({1: self.spec("s1")})
        bad = self.rename(ids[1, None], "")
        self.unreadable(bad)
        remove = self.b.os.remove

        def fail(path):
            if str(path).endswith(bad):
                raise OSError(errno.EIO, "Input/output error", str(path))
            remove(path)

        with mock.patch.object(self.b.os, "remove", fail):
            new = self.install({2: self.spec("s2")})
        self.assertEqual(self.names(), sorted([bad, new[2, None].replace(".conf", "+2.conf")]))

    def test_unreadable_fallback_stays_with_its_files(self):
        for var in ("LoaderEntrySelected", "LoaderEntryDefault"):
            with self.subTest(var):
                self.setUp()
                ids = self.install({1: self.spec("s1")})
                bad = self.rename(ids[1, None], "")
                self.efivar(var, ids[1, None])
                self.unreadable(bad)
                new = self.install({2: self.spec("s2")})
                self.assertEqual(self.names(), sorted([bad, new[2, None].replace(".conf", "+2.conf")]))
                kernels = " ".join(p.name for p in (self.b.BOOT_MOUNT_POINT / "EFI/nixos").iterdir())
                self.assertIn("k-s1-", kernels)
                self.assertIn("i-s1-", kernels)


if __name__ == "__main__":
    unittest.main()
