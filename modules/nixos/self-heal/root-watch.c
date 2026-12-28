// Watches the root file system from memory and restarts the machine through
// a kernel panic (without sysrq, as on cm-pi: directly) once ext4 has
// stopped it (./root-errors.nix). Everything it needs is open and locked
// in RAM before the disk fails: nothing can be read or started afterwards.
//   selfheal-root-watch <grace s> <peer wait s> [<tang peer>[%<interface>]...]
//   env NOT_BEFORE = uptime in s from which it may act
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define HOLD "/run/selfheal-hold"
// selfheal.py (ROOT_MARK) looks for it in the panic's record
#define STOPPED "<2>selfheal: ext4 stopped the root file system after errors, restarting\n"

static int open_or_die(const char *path, int flags) {
  int fd = open(path, flags | O_CLOEXEC);
  if (fd < 0) {
    perror(path);
    exit(1);
  }
  return fd;
}

static void say(int fd, const char *s) {
  if (write(fd, s, strlen(s)) < 0) { /* nothing left to do about it */
  }
}

// 1 = ext4 stopped the file system mounted on /. A deliberate `remount,ro`
// shows "ro" only. The root line is among the first of the table.
static int stopped(int mounts) {
  static char buf[1 << 16];
  size_t n = 0;
  ssize_t r;
  if (lseek(mounts, 0, SEEK_SET) < 0)
    return 0;
  while (n < sizeof buf - 1 && (r = read(mounts, buf + n, sizeof buf - 1 - n)) > 0)
    n += r;
  buf[n] = 0;
  char *save, *f, *l;
  for (l = strtok_r(buf, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
    if (!(f = strstr(l, " / ext4 ")))
      continue;
    char *opts = f + strlen(" / ext4 "), *s2, *o;
    opts[strcspn(opts, " ")] = 0;
    for (o = strtok_r(opts, ",", &s2); o; o = strtok_r(NULL, ",", &s2))
      if (!strcmp(o, "emergency_ro") || !strcmp(o, "shutdown"))
        return 1;
  }
  return 0;
}

// `selfheal hold`: empty = for this boot, a number = until that epoch.
static int held(void) {
  char buf[64];
  int fd = open(HOLD, O_RDONLY | O_CLOEXEC);
  if (fd < 0)
    return 0;
  ssize_t n = read(fd, buf, sizeof buf - 1);
  close(fd);
  if (n <= 0)
    return 1;
  buf[n] = 0;
  char *end;
  double until = strtod(buf, &end);
  return end == buf || until > (double)time(NULL);
}

static int parse(const char *peer, struct addrinfo **a) {
  struct addrinfo hint = {.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV,
                          .ai_socktype = SOCK_STREAM};
  return getaddrinfo(peer, "7654", &hint, a);
}

// 1 = one of the Tang peers answers.
static int answers(int n, char **peers) {
  for (int i = 0; i < n; i++) {
    struct addrinfo *a;
    if (parse(peers[i], &a))
      continue;
    int ok = 0, fd = socket(a->ai_family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd >= 0) {
      ok = !connect(fd, a->ai_addr, a->ai_addrlen);
      struct pollfd p = {.fd = fd, .events = POLLOUT};
      if (!ok && errno == EINPROGRESS && poll(&p, 1, 2000) == 1) {
        int err = 1;
        socklen_t len = sizeof err;
        ok = !getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) && !err;
      }
      close(fd);
    }
    freeaddrinfo(a);
    if (ok)
      return 1;
  }
  return 0;
}

static double uptime(void) {
  struct timespec t;
  clock_gettime(CLOCK_BOOTTIME, &t);
  return t.tv_sec;
}

// Whoever unlocks this machine's disk at boot must be up, or it would wait
// there (./boot-counting.nix has the same rule). But the silence may be our
// own network, which a dead disk can take down. So a peer that answered
// within SEEN_WINDOW before the disk failed (or later) holds the restart
// only until it has been silent for `wait` since; any other silent peer
// holds it without limit. Uptimes in s; seen < 0 = never.
#define SEEN_WINDOW 600
static int may_restart(double now, double failed, double seen, double silent, double wait) {
  if (silent < 0)
    return 1;
  return seen >= 0 && failed - seen <= SEEN_WINDOW &&
         now - (silent > failed ? silent : failed) >= wait;
}

static double seen = -1, silent = -1;

static void ask(int n, char **peers) {
  int ok = n == 0 || answers(n, peers);
  double now = uptime();
  if (ok)
    seen = now;
  if (ok || silent < 0)
    silent = ok ? -1 : now;
}

int main(int argc, char **argv) {
  const char *nb = getenv("NOT_BEFORE");
  if (argc < 3 || !nb) {
    fprintf(stderr, "usage: NOT_BEFORE=<uptime s> selfheal-root-watch <grace s> <peer wait s> [<tang peer>...]\n");
    return 2;
  }
  int grace = atoi(argv[1]), told = 0, told_peer = 0;
  double not_before = atof(nb), wait = atof(argv[2]), next = 0, failed = -1;
  int n = argc - 3;
  char **peers = argv + 3;
  for (int i = 0; i < n; i++) {
    struct addrinfo *a;
    if (parse(peers[i], &a)) {
      fprintf(stderr, "bad peer address: %s\n", peers[i]);
      return 2;
    }
    freeaddrinfo(a);
  }
  int mounts = open_or_die("/proc/self/mounts", O_RDONLY);
  int kmsg = open_or_die("/dev/kmsg", O_WRONLY);
  int panic = open_or_die("/proc/sys/kernel/panic", O_RDWR);
  int sysrq = open("/proc/sysrq-trigger", O_WRONLY | O_CLOEXEC);
  if (mlockall(MCL_CURRENT | MCL_FUTURE)) {
    perror("mlockall");
    return 1;
  }
  for (;; sleep(1)) {
    int bad = stopped(mounts);
    if (bad && failed < 0)
      failed = uptime();
    // all the time, to know when the peer last answered
    if (uptime() >= next) {
      ask(n, peers);
      next = uptime() + 60;
    }
    if (!bad)
      continue;
    if (uptime() < not_before || held()) {
      if (!told++)
        say(kmsg, "<2>selfheal: ext4 stopped the root file system; no restart now (held, or the previous boot ended uncleanly)\n");
      continue;
    }
    ask(n, peers);
    if (!may_restart(uptime(), failed, seen, silent, wait)) {
      if (!told_peer++)
        say(kmsg, "<2>selfheal: ext4 stopped the root file system; no restart while no Tang peer answers\n");
      continue;
    }
    say(kmsg, STOPPED);
    // time for the log to leave the machine
    sleep(grace);
    ask(n, peers);
    if (held() || !may_restart(uptime(), failed, seen, silent, wait))
      continue;
    // 0 = a panicked kernel stays where it is
    char cur[16] = "";
    // pwrite: the kernel drops a write at any offset but 0
    if (pread(panic, cur, sizeof cur - 1, 0) > 0 && atoi(cur) == 0 && pwrite(panic, "10\n", 3, 0) != 3)
      say(kmsg, "<2>selfheal: cannot set kernel.panic\n");
    // again: pstore keeps only the last kilobytes
    say(kmsg, STOPPED);
    if (sysrq >= 0)
      say(sysrq, "c");
    // no sync: the disk can't take it
    reboot(RB_AUTOBOOT);
  }
}
