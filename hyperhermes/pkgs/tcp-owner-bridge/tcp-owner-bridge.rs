// Per-connection bridge from a root-held socket (loopback TCP, or a unix
// socket only the client's group may open) to a backend TCP listener the
// OWNER runs on 127.0.0.1. systemd hands the accepted connection over as
// fd 0/1 (Accept=yes, StandardInput=socket). This process runs as the
// owner. argv[1] is a port base, argv[2] an optional stride (default 1);
// the backend port is base + stride * euid. HERMES_BRIDGE_WAIT_SECS (default
// 0) is how long to wait for a backend that is not listening yet. One that
// still does not listen is a refusal, not a fault of this unit: the client's
// connection closes, the journal gets one line and the exit status is 0, or
// every retry of a client would leave a failed unit. A backend that is not
// the owner's, and every other error, exits 1.
//
// The threat: the backend port belongs to whoever binds it first. When the
// owner's daemon is down, any other local user may bind it and receive the
// owner's traffic (the signed-in user's dashboard session). netfilter
// can gate connect(2) by uid but never bind(2). So the bridge connects,
// then reads /proc/net/tcp and checks that the socket which ACCEPTED this
// connection belongs to the owner's uid. Only then does it forward a
// single byte. TCP loopback has no SO_PEERCRED; the procfs table is the
// kernel's own record of the peer socket's owner, and the check happens on
// the connection itself, so there is no window between check and use.

use std::io;
use std::net::{Ipv4Addr, Shutdown, SocketAddrV4, TcpStream};
use std::os::fd::FromRawFd;
use std::os::unix::net::UnixStream;
use std::process::exit;
use std::time::{Duration, Instant};

#[repr(C)]
struct PollFd {
    fd: i32,
    events: i16,
    revents: i16,
}
const POLLRDHUP: i16 = 0x2000; // Linux, poll(2)

extern "C" {
    fn geteuid() -> u32;
    fn poll(fds: *mut PollFd, nfds: std::ffi::c_ulong, timeout: i32) -> i32;
}

/// Waits up to `ms`; true as soon as the client on fd 0 hung up.
fn client_left(ms: i32) -> bool {
    let mut p = PollFd { fd: 0, events: POLLRDHUP, revents: 0 };
    // SAFETY: one valid pollfd; poll writes only its revents.
    unsafe { poll(&mut p, 1, ms) > 0 && p.revents != 0 }
}

/// uid of the socket whose local end is `local` and whose remote end is
/// `remote`, from /proc/net/tcp. None when absent.
///
/// ESTABLISHED (01), or SYN_RECV (03): connect(2) returns once the
/// handshake's last ACK is sent, but while the listener's accept queue is
/// full (an app with a small backlog under a burst) the kernel drops that
/// ACK and keeps the connection as a request socket until there is room.
/// The kernel prints a request socket with its LISTENER's uid
/// (get_openreq4 in net/ipv4/tcp_ipv4.c), the same uid an accepted socket
/// inherits, so both answer who bound the port.
fn peer_uid(local: SocketAddrV4, remote: SocketAddrV4) -> Option<u32> {
    let table = std::fs::read_to_string("/proc/net/tcp").ok()?;
    let want_local = hex_addr(local);
    let want_remote = hex_addr(remote);
    for line in table.lines().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        // sl local rem st tx:rx tr:when retrnsmt uid timeout inode ...
        if f.len() < 8 {
            continue;
        }
        if f[1] == want_local && f[2] == want_remote && (f[3] == "01" || f[3] == "03") {
            return f[7].parse().ok();
        }
    }
    None
}

/// procfs renders IPv4 as little-endian hex octets and the port as
/// big-endian hex: 127.0.0.1:9118 is 0100007F:239E.
fn hex_addr(a: SocketAddrV4) -> String {
    let o = a.ip().octets();
    format!(
        "{:02X}{:02X}{:02X}{:02X}:{:04X}",
        o[3], o[2], o[1], o[0],
        a.port()
    )
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 2 && args.len() != 3 {
        eprintln!("usage: hermes-tcp-owner-bridge <port-base> [<stride>]");
        exit(2);
    }
    let base: u32 = match args[1].parse() {
        Ok(b) => b,
        Err(_) => {
            eprintln!("bad port base: {}", args[1]);
            exit(2);
        }
    };
    let stride: u32 = match args.get(2).map(|s| s.parse()) {
        None => 1,
        Some(Ok(s)) => s,
        Some(Err(_)) => {
            eprintln!("bad stride: {}", args[2]);
            exit(2);
        }
    };
    // SAFETY: geteuid never fails.
    let uid = unsafe { geteuid() };
    let port = match stride.checked_mul(uid).and_then(|p| p.checked_add(base)) {
        Some(p) if p <= u16::MAX as u32 => p,
        _ => {
            eprintln!("uid {} puts the backend port past 65535", uid);
            exit(2);
        }
    };
    let backend = SocketAddrV4::new(Ipv4Addr::LOCALHOST, port as u16);

    // A connection the table does not show cannot be checked, and then
    // the bridge drops it and dials again, 5 more times after 20, 40, 80,
    // 160 and 320ms (some 0.6s in all). That happens under a burst: the
    // kernel renders /proc/net/tcp a page at a time and resumes each read
    // by position, so while many connections open and close one read can
    // skip a line; and a listener with a short backlog answers with SYN
    // cookies, which keep no socket at all until the backend accepts,
    // which it never does before the client sends (and the bridge sends
    // nothing unchecked). Backing off gives a busy backend room instead of
    // adding dials to the burst. A socket of another uid is final.
    let wait_secs: u64 = std::env::var("HERMES_BRIDGE_WAIT_SECS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let wait_until = Instant::now() + Duration::from_secs(wait_secs.min(600));
    let mut delay = std::time::Duration::from_millis(20);
    let mut retries = 5;
    let target = loop {
        let target = match TcpStream::connect(backend) {
            Ok(s) => s,
            // Nothing listens yet: a backend started on demand for this very
            // connection (the dashboard: systemd starts its unit before the
            // bridge, ../../modules/core/forwards.nix) binds its port some
            // seconds later. Dial again every 100ms while
            // HERMES_BRIDGE_WAIT_SECS lasts; nothing is read from the
            // client meanwhile. Whoever binds the port is checked below as
            // always. A client that hung up while waiting is dropped with
            // its request: delivered late, a token refresh would rotate the
            // token and hand the new one to nobody.
            Err(e) if e.kind() == io::ErrorKind::ConnectionRefused && Instant::now() < wait_until => {
                if client_left(100) {
                    exit(0);
                }
                continue;
            }
            Err(e) => {
                eprintln!("backend {} is down: {}", backend, e);
                exit(if e.kind() == io::ErrorKind::ConnectionRefused { 0 } else { 1 });
            }
        };
        let ours = match target.local_addr() {
            Ok(std::net::SocketAddr::V4(a)) => a,
            _ => {
                eprintln!("backend connection is not IPv4");
                exit(1);
            }
        };
        match peer_uid(backend, ours) {
            Some(owner) if owner == uid => break target,
            Some(owner) => {
                eprintln!(
                    "refusing: backend {} is owned by uid {}, expected {}",
                    backend, owner, uid
                );
                exit(1);
            }
            None if retries > 0 => {
                retries -= 1;
                drop(target);
                std::thread::sleep(delay);
                delay *= 2;
            }
            None => {
                eprintln!("refusing: backend {} not found in /proc/net/tcp", backend);
                exit(1);
            }
        }
    };

    // SAFETY: fd 0 is the accepted SOCK_STREAM connection. StandardInput=
    // socket makes fd 1 the same socket. We take ownership of fd 0 once,
    // here, and never touch fd 0/1 again. UnixStream serves purely for
    // Read/Write/shutdown, which are family-agnostic on a stream socket.
    let client = unsafe { UnixStream::from_raw_fd(0) };

    let (mut c_r, mut c_w) = match client.try_clone() {
        Ok(c) => (client, c),
        Err(e) => {
            eprintln!("dup client: {}", e);
            exit(1);
        }
    };
    let (mut t_r, mut t_w) = match target.try_clone() {
        Ok(t) => (target, t),
        Err(e) => {
            eprintln!("dup backend: {}", e);
            exit(1);
        }
    };

    let client_to_backend = std::thread::spawn(move || {
        let _ = io::copy(&mut c_r, &mut t_w);
        let _ = t_w.shutdown(Shutdown::Write);
    });
    let _ = io::copy(&mut t_r, &mut c_w);
    let _ = c_w.shutdown(Shutdown::Write);
    // The backend closed: the exchange is over (the backends are HTTP
    // servers, which close only once they read no more). End now instead
    // of waiting for the client to close its side: an idle keep-alive
    // client would otherwise keep this instance, and with it the Upholds=
    // of an on-demand backend (forwards.nix), alive after the backend's
    // idle exit, and systemd would start the backend again. Shutting the
    // client's read side wakes the other thread's read with EOF. This holds
    // for every bridged backend (camofox, the api server, published
    // ports): one that half-closes and still reads is not supported.
    let _ = c_w.shutdown(Shutdown::Read);
    let _ = client_to_backend.join();
}
