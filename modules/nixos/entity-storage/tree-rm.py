# tree-rm DIR UID [NAME...]: delete the entries NAME (all without a NAME) of
# DIR, a directory of UID's, as root (./scratch-dirs-age-out.sh): what a
# user's own rm can't, files of root's or of a container's own uids inside.
# The user can rearrange every directory on the way at any moment, so each
# is opened without following a symlink, relative to the one before:
# whatever is swapped meanwhile, only what lies below DIR goes. Never into
# another mount, a bind mount of the same filesystem included: the mount id
# of every opened directory must be DIR's. Exit 1 if anything is left.
import os
import resource
import stat
import sys

FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def mount_of(fd):
    with open(f"/proc/self/fdinfo/{fd}") as f:
        return next(line.split()[1] for line in f if line.startswith("mnt_id:"))


def remove(fd, name, mount):
    """Delete NAME in the directory open on fd; False if something stays."""
    try:
        st = os.stat(name, dir_fd=fd, follow_symlinks=False)
        if not stat.S_ISDIR(st.st_mode):
            os.unlink(name, dir_fd=fd)
            return True
        sub = os.open(name, FLAGS, dir_fd=fd)
    except FileNotFoundError:
        return True
    except OSError as e:
        print(f"{name}: {e.strerror}", file=sys.stderr)
        return False
    try:
        if mount_of(sub) != mount:
            print(f"{name}: another mount, left alone", file=sys.stderr)
            return False
        # A list: a failed entry must not hide the others.
        done = all([remove(sub, n, mount) for n in os.listdir(sub)])
    except OSError as e:
        print(f"{name}: {e.strerror}", file=sys.stderr)
        return False
    finally:
        os.close(sub)
    if not done:
        return False
    try:
        os.rmdir(name, dir_fd=fd)
    except OSError as e:
        print(f"{name}: {e.strerror}", file=sys.stderr)
        return False
    return True


path, uid, names = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
top = os.open("/", FLAGS)
for part in path.strip("/").split("/"):
    if part in ("", ".", ".."):
        sys.exit(f"not a plain path: {path}")
    top = os.open(part, FLAGS, dir_fd=top)
if os.fstat(top).st_uid != uid:
    sys.exit(f"{path} is not owned by uid {uid}")
if any("/" in n or n in ("", ".", "..") for n in names):
    sys.exit("not a name")
sys.setrecursionlimit(10000)
# One descriptor per level.
hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
resource.setrlimit(resource.RLIMIT_NOFILE, (hard, hard))
sys.exit(0 if all([remove(top, n, mount_of(top)) for n in names or os.listdir(top)]) else 1)
