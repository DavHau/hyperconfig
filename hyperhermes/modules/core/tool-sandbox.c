/* hermes-tool-sandbox: run a command confined for an agent's tools
 * (./tool-sandbox.nix). Applies, then execs the command:
 *   - Landlock (filesystem): only the listed hierarchies, read-only
 *     (--ro), read+execute (--rox) or read-write (--rw); everything else
 *     (the agent's state dir with its .env, credentials, other homes) is
 *     refused by path, whatever the uid's permissions say;
 *   - Landlock (network, ABI >= 4): TCP connect only to the listed
 *     ports, no TCP bind (--connect-tcp; none = no TCP at all);
 *   - Landlock scoping (ABI >= 6): no signals to processes outside the
 *     sandbox, no abstract unix sockets;
 *   - seccomp: socket(AF_UNIX, ...) fails with EPERM. Landlock below ABI 9
 *     cannot refuse pathname unix sockets, and those reach the agent's
 *     user manager (systemd-run --user starts a process outside every
 *     sandbox), the gateway's control socket and the nix daemon;
 *     socketpair() stays (Python's asyncio needs it);
 *   - --unset NAME: removes an environment variable (the agent's secrets).
 * Fails closed: a kernel without Landlock filesystem support, or a rule
 * that cannot be added for an existing path, ends with exit 126 and
 * nothing runs. A missing path is skipped (homes and skill dirs come and
 * go).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/landlock.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef LANDLOCK_ACCESS_FS_REFER
#define LANDLOCK_ACCESS_FS_REFER (1ULL << 13)
#endif
#ifndef LANDLOCK_ACCESS_FS_TRUNCATE
#define LANDLOCK_ACCESS_FS_TRUNCATE (1ULL << 14)
#endif
#ifndef LANDLOCK_ACCESS_FS_IOCTL_DEV
#define LANDLOCK_ACCESS_FS_IOCTL_DEV (1ULL << 15)
#endif
#ifndef LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET
#define LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)
#define LANDLOCK_SCOPE_SIGNAL (1ULL << 1)
#endif

#define FS_READ (LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR)
#define FS_WRITE                                                                                   \
  (LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_REMOVE_DIR | LANDLOCK_ACCESS_FS_REMOVE_FILE | \
   LANDLOCK_ACCESS_FS_MAKE_CHAR | LANDLOCK_ACCESS_FS_MAKE_DIR | LANDLOCK_ACCESS_FS_MAKE_REG |       \
   LANDLOCK_ACCESS_FS_MAKE_SOCK | LANDLOCK_ACCESS_FS_MAKE_FIFO | LANDLOCK_ACCESS_FS_MAKE_BLOCK |    \
   LANDLOCK_ACCESS_FS_MAKE_SYM)

static void die(const char *what) {
  fprintf(stderr, "hermes-tool-sandbox: %s: %s\n", what, strerror(errno));
  exit(126);
}

static int abi;
static __u64 fs_all;

static __u64 mask(__u64 a) { return a & fs_all; }

static void add_path(int rs, const char *path, __u64 access) {
  int fd = open(path, O_PATH | O_CLOEXEC);
  if (fd < 0) {
    if (errno == ENOENT || errno == EACCES) return; /* not there (or not ours): nothing to allow */
    die(path);
  }
  struct landlock_path_beneath_attr pb = {.allowed_access = mask(access), .parent_fd = fd};
  /* A file (not a directory) takes file rights only. */
  if (syscall(SYS_landlock_add_rule, rs, LANDLOCK_RULE_PATH_BENEATH, &pb, 0)) {
    pb.allowed_access &= mask(LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE |
                              LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_TRUNCATE |
                              LANDLOCK_ACCESS_FS_IOCTL_DEV);
    if (syscall(SYS_landlock_add_rule, rs, LANDLOCK_RULE_PATH_BENEATH, &pb, 0)) die(path);
  }
  close(fd);
}

static void deny_unix_sockets(void) {
  struct sock_filter f[] = {
      BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AUDIT_ARCH_X86_64, 1, 0),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
      BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
      /* x32 syscall numbers (bit 30) would bypass the check below */
      BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 0, 3),
      BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0])),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 0, 1),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (EPERM & SECCOMP_RET_DATA)),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog prog = {.len = sizeof(f) / sizeof(f[0]), .filter = f};
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog)) die("seccomp");
}

int main(int argc, char **argv) {
  abi = (int)syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
  if (abi < 1) die("landlock unavailable");
  fs_all = FS_READ | FS_WRITE | LANDLOCK_ACCESS_FS_EXECUTE;
  if (abi >= 2) fs_all |= LANDLOCK_ACCESS_FS_REFER;
  if (abi >= 3) fs_all |= LANDLOCK_ACCESS_FS_TRUNCATE;
  if (abi >= 5) fs_all |= LANDLOCK_ACCESS_FS_IOCTL_DEV;

  struct landlock_ruleset_attr ra = {.handled_access_fs = fs_all};
  size_t ra_size = offsetof(struct landlock_ruleset_attr, handled_access_net);
  if (abi >= 4) {
    ra.handled_access_net = LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP;
    ra_size = offsetof(struct landlock_ruleset_attr, scoped);
  }
  if (abi >= 6) {
    ra.scoped = LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET | LANDLOCK_SCOPE_SIGNAL;
    ra_size = sizeof(ra);
  }
  int rs = (int)syscall(SYS_landlock_create_ruleset, &ra, ra_size, 0);
  if (rs < 0) die("landlock_create_ruleset");

  int i = 1;
  for (; i < argc; i++) {
    const char *o = argv[i];
    if (!strcmp(o, "--")) { i++; break; }
    if (i + 1 >= argc) { errno = EINVAL; die(o); }
    const char *v = argv[++i];
    if (!strcmp(o, "--ro")) add_path(rs, v, FS_READ);
    else if (!strcmp(o, "--rox")) add_path(rs, v, FS_READ | LANDLOCK_ACCESS_FS_EXECUTE);
    else if (!strcmp(o, "--rw"))
      add_path(rs, v, FS_READ | FS_WRITE | LANDLOCK_ACCESS_FS_REFER | LANDLOCK_ACCESS_FS_TRUNCATE |
                          LANDLOCK_ACCESS_FS_IOCTL_DEV);
    else if (!strcmp(o, "--rwx"))
      add_path(rs, v, fs_all);
    else if (!strcmp(o, "--connect-tcp")) {
      if (abi < 4) continue; /* the host firewall still applies */
      struct landlock_net_port_attr np = {.allowed_access = LANDLOCK_ACCESS_NET_CONNECT_TCP,
                                          .port = strtoull(v, NULL, 10)};
      if (syscall(SYS_landlock_add_rule, rs, LANDLOCK_RULE_NET_PORT, &np, 0)) die(v);
    } else if (!strcmp(o, "--unset")) unsetenv(v);
    else { errno = EINVAL; die(o); }
  }
  if (i >= argc) { errno = EINVAL; die("no command"); }

  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) die("no_new_privs");
  deny_unix_sockets();
  if (syscall(SYS_landlock_restrict_self, rs, 0)) die("landlock_restrict_self");
  close(rs);
  execvp(argv[i], argv + i);
  die(argv[i]);
}
