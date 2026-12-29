# entity-storage-ext4-tag HOME HOME_ID SCRATCH_ID REL...: put every file
# of the home into one of its two ext4 project quotas (./ext4.nix): the
# trees at REL (relative to HOME, the scratch tier) get SCRATCH_ID, the
# rest of the home HOME_ID. Directories also get the inherit flag, so what
# is created later below them lands in the same project, and a rename
# across the two fails with EXDEV (mv copies instead).
#
# Runs as the home's user (entity-storage-ext4 starts it with setpriv,
# keeping only CAP_SYS_RESOURCE, so moving a file's charge back into a
# full project is not refused): the owner of a file may set its project
# id, and whatever the user swaps for a symlink meanwhile leads only to
# what the user owns anyway. Even so
# it never follows a symlink (O_NOFOLLOW, relative to the opened parent),
# never leaves the filesystem (st_dev), and only writes the attribute when
# it differs (setting it bumps ctime, which the scratch age-out reads).
# Files it may not change (another uid's: root's, a container's subuids)
# are counted and left alone. Prints one summary line; exit 0 unless the
# home itself can't be opened.
import errno
import fcntl
import fnmatch
import os
import stat
import struct
import sys

FS_IOC_FSGETXATTR = 0x801C581F
FS_IOC_FSSETXATTR = 0x401C5820
FS_XFLAG_PROJINHERIT = 0x200
FMT = "IIIII12s"  # fsx_xflags, extsize, nextents, projid, cowextsize, pad

home, home_id, scratch_id = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
scratch = {os.path.normpath(r) for r in sys.argv[4:]}
globs = [p.split("/") for p in scratch if set(p) & set("*?")]
counts = {"changed": 0, "ok": 0, "foreign": 0, "error": 0}


def in_scratch(rel):
    if rel in scratch:
        return True
    parts = rel.split("/")
    return any(len(g) == len(parts) and all(map(fnmatch.fnmatchcase, parts, g)) for g in globs)


def tag(fd, want, is_dir, nlink=1):
    buf = fcntl.ioctl(fd, FS_IOC_FSGETXATTR, bytes(struct.calcsize(FMT)))
    flags, extsize, nextents, projid, cow, pad = struct.unpack(FMT, buf)
    newflags = flags | FS_XFLAG_PROJINHERIT if is_dir else flags
    # A file hardlinked into both tiers (uv links ~/.cache/uv files into
    # venvs) keeps whichever tier it has: flipping it on every walk would
    # bump its ctime daily, and the cache entry would never age out.
    if projid == want and newflags == flags or (nlink > 1 and projid in (home_id, scratch_id)):
        counts["ok"] += 1
        return
    fcntl.ioctl(fd, FS_IOC_FSSETXATTR, struct.pack(FMT, newflags, extsize, nextents, want, cow, pad))
    counts["changed"] += 1


def walk(dirfd, rel, want, dev, uid):
    """Tag the directory open on dirfd (at rel), then its tree (post-order
    would not matter: every entry is checked on every full walk)."""
    try:
        tag(dirfd, want, True)
    except OSError as e:
        counts["foreign" if e.errno == errno.EPERM else "error"] += 1
    try:
        names = os.listdir(dirfd)
    except OSError:
        counts["error"] += 1
        return
    for name in names:
        crel = name if rel == "." else f"{rel}/{name}"
        cwant = scratch_id if in_scratch(crel) else want
        try:
            st = os.stat(name, dir_fd=dirfd, follow_symlinks=False)
        except FileNotFoundError:
            continue
        if st.st_dev != dev or stat.S_ISLNK(st.st_mode):
            continue
        if not (stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode)):
            continue  # sockets, fifos, devices: no ioctl, no blocks
        if st.st_uid != uid and not stat.S_ISDIR(st.st_mode):
            counts["foreign"] += 1  # a directory is counted by walk()
            continue
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
        if stat.S_ISDIR(st.st_mode):
            flags |= os.O_DIRECTORY
        try:
            flags_try = flags | os.O_NOATIME
            try:
                fd = os.open(name, flags_try, dir_fd=dirfd)
            except PermissionError:
                fd = os.open(name, flags, dir_fd=dirfd)
        except OSError:
            counts["error"] += 1
            continue
        try:
            if os.fstat(fd).st_ino != st.st_ino:
                continue  # swapped meanwhile
            if stat.S_ISDIR(st.st_mode):
                walk(fd, crel, cwant, dev, uid)
            else:
                try:
                    tag(fd, cwant, False, st.st_nlink)
                except OSError as e:
                    counts["foreign" if e.errno == errno.EPERM else "error"] += 1
        finally:
            os.close(fd)


try:
    root = os.open(home, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
except OSError as e:
    print(f"cannot open {home}: {e}")
    sys.exit(1)
st = os.fstat(root)
if st.st_uid != os.getuid():
    print(f"{home} is not owned by uid {os.getuid()}")
    sys.exit(1)
walk(root, ".", home_id, st.st_dev, st.st_uid)
print(" ".join(f"{k}={v}" for k, v in counts.items()))
