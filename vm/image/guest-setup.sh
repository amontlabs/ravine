#!/bin/bash
# Runs once, as root, inside the base computer after cloud-init's first boot. It leaves a disk
# every computer can start from: a network setup that does not depend on the MAC address (a fork
# gets a new one), new SSH host keys for a fork (a ravine.fork= token on the kernel's command line
# that the disk has not seen yet), only the ed25519 host key, background timers off, and
# cloud-init off for every later boot. It also installs what a sign-in and a computer's own
# certificate authority need: the BROWSER command that hands a link to the Mac, the forwarder that
# passes the Mac's callback to the program waiting on the computer's loopback, the agent that
# lists the computer's listening ports and bridges the Mac's connections to them, and the boot step
# that trusts the CA the Mac offers. Run it again on a prepared disk and it changes nothing.
set -euo pipefail
rm -f /etc/netplan/*.yaml
printf 'network:\n  version: 2\n  ethernets:\n    all:\n      match: {name: "en*"}\n      dhcp4: true\n' > /etc/netplan/60-ravine.yaml
chmod 600 /etc/netplan/60-ravine.yaml

cat > /usr/local/sbin/ravine-fork-identity <<'S'
#!/bin/sh
f=$(sed -n 's/.*ravine\.fork=\([0-9a-f]*\).*/\1/p' /proc/cmdline)
[ -n "$f" ] || exit 0
[ "$(cat /var/lib/ravine-fork 2>/dev/null)" = "$f" ] && exit 0
rm -f /etc/ssh/ssh_host_*
ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
# Rotate machine-id and hostname so a fork has its own identity (`B10`).
rm -f /etc/machine-id /var/lib/dbus/machine-id
systemd-machine-id-setup >/dev/null 2>&1 || true
short=$(printf '%s' "$f" | cut -c1-8)
if [ -n "$short" ]; then
  printf 'ravine-%s\n' "$short" > /etc/hostname
  hostname "ravine-$short" 2>/dev/null || true
fi
# Clear inherited user crontabs and disable user systemd timers so parent schedules never run in a fork.
rm -f /var/spool/cron/crontabs/* 2>/dev/null || true
find /home/ -mindepth 6 -maxdepth 6 -path '*/.config/systemd/user/timers.target.wants/*.timer' \( -type f -o -type l \) -delete 2>/dev/null || true
find /root/.config/systemd/user/timers.target.wants -mindepth 1 -maxdepth 1 -name '*.timer' \( -type f -o -type l \) -delete 2>/dev/null || true
# The Mac pins the key it reads at the first SSH session, for good. A token on the disk always has its
# key there, and both are there before sshd starts: a power cut never has the fork make another.
sync
echo "$f" > /var/lib/ravine-fork
sync
S
chmod 755 /usr/local/sbin/ravine-fork-identity
cat > /etc/systemd/system/ravine-fork-identity.service <<'U'
[Unit]
Description=New SSH host keys for a fork
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target ssh.service sshd-vsock.socket
ConditionKernelCommandLine=ravine.fork
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ravine-fork-identity
[Install]
WantedBy=sysinit.target
U
systemctl enable ravine-fork-identity.service > /dev/null 2>&1
printf 'HostKey /etc/ssh/ssh_host_ed25519_key\n' > /etc/ssh/sshd_config.d/10-ravine.conf

# Nothing in the image mounts or looks for the partitions the cloud image had.
systemctl mask udisks2.service > /dev/null 2>&1 || true
for t in apt-daily.timer apt-daily-upgrade.timer man-db.timer motd-news.timer fstrim.timer \
         e2scrub_all.timer update-notifier-download.timer update-notifier-motd.timer; do
  systemctl disable --now "$t" > /dev/null 2>&1 || true
done
touch /etc/cloud/cloud-init.disabled

# --- Sign-in and the computer's certificate authority. Python 3 is on the image and its socket
# module has AF_VSOCK, so nothing else is installed. The Mac is vsock CID 2.

# `BROWSER` for a program that signs in. One link in, one SILK frame to the Mac's port 2201; the
# checks are those of engine/src/helper/signin/url.zig (checkOuter), which the Mac applies again.
cat > /usr/local/bin/ravine-browser <<'S'
#!/usr/bin/python3 -I
import socket
import struct
import sys

HOST_CID = 2
PORT = 2201
LINK_MAX = 3072
TIMEOUT = 5


HEX = b"0123456789abcdefABCDEF"
PRIVATE_TAILS = ("localhost", "local", "localdomain", "internal", "lan", "home", "corp", "intranet", "arpa")


def ascii_alnum(c):
    return 0x30 <= c <= 0x39 or 0x41 <= c <= 0x5A or 0x61 <= c <= 0x7A


def decoded_ok(text):
    i = 0
    while i < len(text):
        if text[i] == 0x25:
            digits = text[i + 1 : i + 3]
            if len(digits) != 2 or any(c not in HEX for c in digits):
                return False
            byte = int(digits, 16)
            if byte < 0x20 or byte == 0x7F:
                return False
            i += 3
        else:
            i += 1
    return True


def ipv4(text):
    parts = text.split(b".")
    if len(parts) != 4:
        return None
    out = []
    for part in parts:
        if not 0 < len(part) <= 3 or not part.isdigit() or (len(part) > 1 and part[:1] == b"0"):
            return None
        if int(part) > 255:
            return None
        out.append(int(part))
    return out


def ipv4_public(a):
    if a[0] in (0, 10, 127) or a[0] >= 224:
        return False
    if a[0] == 100 and 64 <= a[1] <= 127:
        return False
    if a[0] == 169 and a[1] == 254:
        return False
    if a[0] == 172 and 16 <= a[1] <= 31:
        return False
    if a[0] == 192 and (a[1:3] == [0, 0] or a[1:3] == [0, 2] or a[1] == 168):
        return False
    if a[0] == 198 and (a[1] in (18, 19) or a[1:3] == [51, 100]):
        return False
    if a[0] == 203 and a[1:3] == [0, 113]:
        return False
    return True


def groups(text):
    if not text:
        return []
    out = []
    for part in text.split(b":"):
        if not 0 < len(part) <= 4 or any(c not in HEX for c in part):
            return None
        out.append(int(part, 16))
    return out


def ipv6(text):
    if not 2 <= len(text) <= 39:
        return None
    gap = text.find(b"::")
    if gap >= 0:
        if b"::" in text[gap + 1 :]:
            return None
        head, tail = groups(text[:gap]), groups(text[gap + 2 :])
        if head is None or tail is None or len(head) + len(tail) > 7:
            return None
        return head + [0] * (8 - len(head) - len(tail)) + tail
    g = groups(text)
    return g if g is not None and len(g) == 8 else None


def ipv6_public(g):
    if g[0] & 0xE000 != 0x2000:
        return False
    if g[0] == 0x2001 and g[1] in (0, 0x0DB8):
        return False
    if g[0] == 0x2002:
        return False
    if g[0] == 0x3FFF and g[1] & 0xF000 == 0:
        return False
    return True


def host_ok(host):
    if not host:
        return False
    if host[:1] == b"[":
        if len(host) < 3 or host[-1:] != b"]":
            return False
        g = ipv6(host[1:-1])
        return g is not None and ipv6_public(g)
    last = host.rsplit(b".", 1)[-1]
    if not last:
        return False
    if 0x30 <= last[0] <= 0x39:
        a = ipv4(host)
        return a is not None and ipv4_public(a)
    if b"." not in host:
        return False
    for label in host.split(b"."):
        if not 0 < len(label) <= 63 or label[:1] == b"-" or label[-1:] == b"-":
            return False
        if any(not ascii_alnum(c) and c != 0x2D for c in label):
            return False
    return last.lower().decode() not in PRIVATE_TAILS


def port_ok(digits):
    if not 0 < len(digits) <= 5 or not digits.isdigit() or (len(digits) > 1 and digits[:1] == b"0"):
        return False
    return 0 < int(digits) <= 65535


def check(link):
    # The rules of checkOuter in engine/src/helper/signin/url.zig.
    try:
        raw = link.encode("utf-8")
    except UnicodeError:
        return None
    if not 0 < len(raw) <= LINK_MAX:
        return None
    for byte in raw:
        if byte <= 0x20 or byte >= 0x7F or byte == 0x5C:
            return None
    if raw[:8].lower() != b"https://":
        return None
    rest = raw[8:]
    end = len(rest)
    for i, c in enumerate(rest):
        if c in b"/?#":
            end = i
            break
    authority, after = rest[:end], rest[end:]
    if b"@" in authority or not authority:
        return None
    if authority[:1] == b"[":
        close = authority.find(b"]")
        if close < 0:
            return None
        host, tail = authority[: close + 1], authority[close + 1 :]
        if tail and tail[:1] != b":":
            return None
        digits = tail[1:] if tail else None
    elif b":" in authority:
        host, digits = authority.split(b":", 1)
    else:
        host, digits = authority, None
    if not host_ok(host) or len(host) > 253:
        return None
    if digits is not None and not port_ok(digits):
        return None
    if b"#" in after:
        return None
    q = after.find(b"?")
    if q >= 0 and not decoded_ok(after[q + 1 :]):
        return None
    if not decoded_ok(after if q < 0 else after[:q]):
        return None
    return raw


def frame(raw):
    return b"SILK" + struct.pack(">H", len(raw)) + raw


def vsock_connect(cid, port, timeout):
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout)
        s.connect((cid, port))
    except BaseException:
        s.close()
        raise
    return s


def main(argv):
    if len(argv) != 2:
        return 2
    raw = check(argv[1])
    if raw is None:
        return 3
    try:
        s = vsock_connect(HOST_CID, PORT, TIMEOUT)
        try:
            s.sendall(frame(raw))
        finally:
            s.close()
    except (OSError, AttributeError):
        return 4
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
S
chmod 755 /usr/local/bin/ravine-browser

# Passes a sign-in callback to the program waiting on the computer's loopback. The Mac's frame is
# SILC, the port in two bytes (1024 or more), then the browser's request, then its end; the reply
# goes back as it comes. At most four at once, each with 15 s in all, a request of at most 64 KiB
# and a reply of at most 1 MiB. Only loopback is ever connected to.
cat > /usr/local/sbin/ravine-callback <<'S'
#!/usr/bin/python3 -I
import socket
import struct
import sys
import threading
import time

PORT = 2202
WORKERS = 4
TIMEOUT = 15
REQUEST_MAX = 64 * 1024
REPLY_MAX = 1024 * 1024


def left(deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError("deadline")
    return remaining


def read_exact(conn, n, deadline):
    buf = b""
    while len(buf) < n:
        conn.settimeout(left(deadline))
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError("short read")
        buf += chunk
    return buf


def read_until_eof(conn, cap, deadline):
    buf = bytearray()
    while True:
        conn.settimeout(left(deadline))
        chunk = conn.recv(min(16384, cap + 1 - len(buf)))
        if not chunk:
            return bytes(buf)
        buf += chunk
        if len(buf) > cap:
            raise ValueError("too long")


def close_after_reply(request):
    # The program's server is not told the request has ended by a half-close, which some read as
    # the client gone. It is told by `Connection: close` in the head, which it answers and ends.
    # Everything else of the request stays as it was.
    end = request.find(b"\r\n\r\n")
    if end < 0:
        return request
    kept = []
    dropping = False
    for i, line in enumerate(request[:end].split(b"\r\n")):
        if i > 0 and line[:1] in (b" ", b"\t"):
            if not dropping:
                kept.append(line)
            continue
        dropping = i > 0 and line.split(b":", 1)[0].strip().lower() == b"connection"
        if not dropping:
            kept.append(line)
    return b"\r\n".join(kept) + b"\r\nConnection: close" + request[end:]


def connect_loopback(port, deadline):
    last = None
    for family, host in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        s = socket.socket(family, socket.SOCK_STREAM)
        try:
            s.settimeout(left(deadline))
            s.connect((host, port))
            return s
        except OSError as e:
            s.close()
            last = e
    raise last


def handle(conn):
    up = None
    try:
        deadline = time.monotonic() + TIMEOUT
        head = read_exact(conn, 6, deadline)
        magic, port = struct.unpack(">4sH", head)
        if magic != b"SILC" or port < 1024:
            return
        request = close_after_reply(read_until_eof(conn, REQUEST_MAX, deadline))
        up = connect_loopback(port, deadline)
        up.settimeout(left(deadline))
        up.sendall(request)
        sent = 0
        while sent < REPLY_MAX:
            up.settimeout(left(deadline))
            chunk = up.recv(min(16384, REPLY_MAX - sent))
            if not chunk:
                break
            conn.settimeout(left(deadline))
            conn.sendall(chunk)
            sent += len(chunk)
    except (OSError, EOFError, ValueError):
        pass
    finally:
        if up is not None:
            up.close()
        conn.close()


def serve(listener):
    slots = threading.BoundedSemaphore(WORKERS)

    def work(conn):
        try:
            handle(conn)
        finally:
            slots.release()

    while True:
        try:
            conn, _ = listener.accept()
        except OSError:
            time.sleep(0.1)
            continue
        if not slots.acquire(blocking=False):
            conn.close()
            continue
        try:
            threading.Thread(target=work, args=(conn,), daemon=True).start()
        except (RuntimeError, OSError):
            slots.release()
            conn.close()


def main():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(8)
    serve(listener)


if __name__ == "__main__":
    sys.exit(main())
S
chmod 755 /usr/local/sbin/ravine-callback
cat > /etc/systemd/system/ravine-callback.service <<'U'
[Unit]
Description=Sign-in callbacks from the Mac to this computer's loopback
After=network.target
[Service]
ExecStart=/usr/local/sbin/ravine-callback
Restart=always
RestartSec=1
User=nobody
Group=nogroup
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
U

# Lists the computer's listening TCP ports and bridges the Mac's connections to them
# (`ports-reached-from-your-mac`). The Mac connects to vsock port 2205 and writes SILP, to which
# the reply is the count of listeners in two bytes, then each as its port in two bytes and one
# byte that is 1 when it listens on loopback only; ports 1024 and up, at most 64. Or the Mac
# writes SILT and a port in two bytes: the agent connects 127.0.0.1, then ::1, then an address
# the listener bound, answers one byte (0 connected, 1 refused), then passes bytes both ways
# until both sides end, or until nothing moves for 10 minutes. At most 64 bridges at
# once; a connection still sending its first bytes holds one of 8 other slots, so bridges never
# keep the Mac from reading the listeners. What it lists is a report: nothing is opened because
# of it.
cat > /usr/local/sbin/ravine-ports <<'S'
#!/usr/bin/python3 -I
import os
import select
import socket
import struct
import sys
import threading
import time

PORT = 2205
BRIDGES = 64
# Connections not yet a bridge: reading their first bytes, or answering SILP.
HEADS = 8
# How long a bridge that lost a side, or whose bytes one side does not take, may stay still: a
# program that never ends its answer never holds its slot for ever. A quiet bridge whose two sides
# are open lasts as long as they are.
IDLE_TIMEOUT = 600
LISTENERS_MAX = 64
HEAD_TIMEOUT = 5
CONNECT_TIMEOUT = 5
CHUNK = 65536
LISTEN = "0A"


def ipv4(hexaddr):
    return socket.inet_ntop(socket.AF_INET, struct.pack("<I", int(hexaddr, 16)))


def ipv6(hexaddr):
    words = [struct.pack("<I", int(hexaddr[i:i + 8], 16)) for i in range(0, 32, 8)]
    return socket.inet_ntop(socket.AF_INET6, b"".join(words))


def listening():
    # {port: set of bound addresses}, read from the kernel's own tables.
    found = {}
    for path, family, parse in (("/proc/net/tcp", socket.AF_INET, ipv4), ("/proc/net/tcp6", socket.AF_INET6, ipv6)):
        try:
            with open(path) as f:
                next(f, None)
                for line in f:
                    fields = line.split()
                    if len(fields) < 4 or fields[3] != LISTEN:
                        continue
                    addr, port = fields[1].split(":")
                    found.setdefault(int(port, 16), set()).add((family, parse(addr)))
        except (OSError, ValueError):
            continue
    return found


def loopback(family, addr):
    if family == socket.AF_INET:
        return addr.startswith("127.")
    return addr == "::1" or addr.startswith("::ffff:127.")


def wildcard(family, addr):
    return addr in ("0.0.0.0", "::")


def listing():
    # Ports 1024 and up: where programs a user runs listen. Ports below are the system's own.
    rows = []
    for port, addrs in sorted(listening().items()):
        if port < 1024:
            continue
        only_loopback = all(loopback(f, a) for f, a in addrs)
        rows.append(struct.pack(">HB", port, 1 if only_loopback else 0))
        if len(rows) == LISTENERS_MAX:
            break
    return struct.pack(">H", len(rows)) + b"".join(rows)


def targets(port):
    # Loopback first: a listener on 127.0.0.1, ::1 or every address answers there. One bound to
    # another address of the computer only is reached at that address.
    addrs = listening().get(port, set())
    out = [(socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")]
    for family, addr in sorted(addrs):
        if not loopback(family, addr) and not wildcard(family, addr):
            out.append((family, addr))
    return out


def connect(port):
    for family, host in targets(port):
        s = socket.socket(family, socket.SOCK_STREAM)
        try:
            s.settimeout(CONNECT_TIMEOUT)
            s.connect((host, port))
            s.settimeout(None)
            return s
        except OSError:
            s.close()
    return None


def read_exact(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError("short read")
        buf += chunk
    return buf


def pump(conn, up, idle=IDLE_TIMEOUT):
    # Bytes both ways between the Mac (`conn`) and the program (`up`), until both sides ended or,
    # once one did or while bytes wait for one, nothing moved for `idle` seconds. Neither way waits
    # for the other, so what a program says to an upload it does not take, then or as it closes, is
    # passed on. A side that ends its writing is told by a half-close, so a request/reply protocol
    # sees its end.
    peer = {conn: up, up: conn}
    waiting = {conn: b"", up: b""}
    hears = {conn: True, up: True}
    for s in (conn, up):
        s.setblocking(False)
    while hears[conn] or hears[up] or waiting[conn] or waiting[up]:
        # A side is read once the other took all it said before.
        reads = [s for s in (conn, up) if hears[s] and not waiting[peer[s]]]
        writes = [s for s in (conn, up) if waiting[s]]
        quiet = hears[conn] and hears[up] and not writes
        readable, writable, _ = select.select(reads, writes, [], None if quiet else idle)
        if not readable and not writable:
            return
        for s in writable:
            try:
                waiting[s] = waiting[s][s.send(waiting[s]):]
            except BlockingIOError:
                continue
            except OSError:
                if s is conn:
                    return
                # The program takes no more: only what it said is still passed on.
                waiting[up] = b""
                hears[conn] = False
        for s in readable:
            if not hears[s]:
                continue
            try:
                data = s.recv(CHUNK)
            except BlockingIOError:
                continue
            except OSError:
                data = b""
            if data:
                waiting[peer[s]] = data
                continue
            hears[s] = False
            try:
                peer[s].shutdown(socket.SHUT_WR)
            except OSError:
                pass


def handle(conn, heads, bridges):
    # Holds a slot of `heads` on entry; gives it back once the connection is a bridge, or ended.
    up = None
    head_held = True
    bridge_held = False
    try:
        conn.settimeout(HEAD_TIMEOUT)
        magic = read_exact(conn, 4)
        if magic == b"SILP":
            conn.sendall(listing())
            return
        if magic != b"SILT":
            return
        (port,) = struct.unpack(">H", read_exact(conn, 2))
        if port == 0:
            return
        if not bridges.acquire(blocking=False):
            # Every bridge is in use: refused, as a port nothing listens on.
            conn.sendall(b"\x01")
            return
        bridge_held = True
        heads.release()
        head_held = False
        up = connect(port)
        if up is None:
            conn.sendall(b"\x01")
            return
        conn.sendall(b"\x00")
        conn.settimeout(None)
        pump(conn, up)
    except (OSError, EOFError, ValueError):
        pass
    finally:
        if up is not None:
            up.close()
        conn.close()
        if head_held:
            heads.release()
        if bridge_held:
            bridges.release()


def serve(listener):
    heads = threading.BoundedSemaphore(HEADS)
    bridges = threading.BoundedSemaphore(BRIDGES)

    def work(conn):
        handle(conn, heads, bridges)

    while True:
        try:
            conn, _ = listener.accept()
        except OSError:
            time.sleep(0.1)
            continue
        if not heads.acquire(blocking=False):
            conn.close()
            continue
        try:
            threading.Thread(target=work, args=(conn,), daemon=True).start()
        except (RuntimeError, OSError):
            heads.release()
            conn.close()


def main():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(16)
    serve(listener)


if __name__ == "__main__":
    sys.exit(main())
S
chmod 755 /usr/local/sbin/ravine-ports
cat > /etc/systemd/system/ravine-ports.service <<'U'
[Unit]
Description=Ports of this computer reached from the Mac
After=network.target
[Service]
ExecStart=/usr/local/sbin/ravine-ports
Restart=always
RestartSec=1
User=nobody
Group=nogroup
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
U

# Trusts the certificate authority of this computer, which the Mac offers on its vsock port 2203
# at every boot (a fork has its own). A Mac that offers none, or no Mac at all, leaves the boot as
# it was. Only one PEM certificate is taken; nothing that names a private key is.
cat > /usr/local/sbin/ravine-ca-install <<'S'
#!/usr/bin/python3 -I
import os
import re
import socket
import subprocess
import sys
import time

HOST_CID = 2
PORT = 2203
TIMEOUT = 5
TOTAL = 10
MAX = 8192
CERT = "/usr/local/share/ca-certificates/ravine-ca.crt"
LINK = "/etc/ssl/certs/ravine-ca.pem"
PEM = re.compile(
    rb"-----BEGIN CERTIFICATE-----\n(?:[A-Za-z0-9+/]+={0,2}\n)+-----END CERTIFICATE-----\n?"
)


def vsock_connect(cid, port, timeout):
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout)
        s.connect((cid, port))
    except BaseException:
        s.close()
        raise
    return s


def fetch():
    deadline = time.monotonic() + TOTAL
    s = vsock_connect(HOST_CID, PORT, TIMEOUT)
    try:
        buf = bytearray()
        while len(buf) <= MAX:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("no end of the offer in %d s" % TOTAL)
            s.settimeout(left)
            chunk = s.recv(MAX + 1 - len(buf))
            if not chunk:
                break
            buf += chunk
        return bytes(buf)
    finally:
        s.close()


def valid(pem):
    if len(pem) > MAX or b"PRIVATE KEY" in pem or PEM.fullmatch(pem) is None:
        return False
    try:
        r = subprocess.run(["openssl", "x509", "-noout"], input=pem, capture_output=True, timeout=10)
    except FileNotFoundError:
        return True
    except subprocess.SubprocessError:
        return False
    return r.returncode == 0


def write_atomic(path, data):
    tmp = os.path.join(os.path.dirname(path), ".ravine-ca.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main():
    try:
        pem = fetch()
    except (OSError, AttributeError) as e:
        print("ravine-ca-install: no CA offered (%s)" % e, file=sys.stderr)
        return 0
    if not pem:
        return 0
    if not valid(pem):
        print("ravine-ca-install: not a single PEM certificate, nothing installed", file=sys.stderr)
        return 1
    if not pem.endswith(b"\n"):
        pem += b"\n"
    try:
        with open(CERT, "rb") as f:
            same = f.read() == pem
    except OSError:
        same = False
    if same and os.path.exists(LINK):
        return 0
    write_atomic(CERT, pem)
    return subprocess.call(["update-ca-certificates", "--fresh"], stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    sys.exit(main())
S
chmod 755 /usr/local/sbin/ravine-ca-install
cat > /etc/systemd/system/ravine-ca-install.service <<'U'
[Unit]
Description=Trust this computer's certificate authority
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target ssh.service sshd-vsock.socket shutdown.target
Conflicts=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=15
ExecStart=/usr/local/sbin/ravine-ca-install
NoNewPrivileges=yes
[Install]
WantedBy=sysinit.target
U

# Syncs attached secret placeholder environment variables from the Mac on vsock port 2204 (`B2`).
# Only strictly validated `VAR=ravine-secret-<16hex>` lines are ever written to `/run/ravine/secrets.env`.
cat > /usr/local/bin/ravine-env-sync <<'S'
#!/usr/bin/python3 -I
import os
import re
import socket
import sys

HOST_CID = 2
PORT = 2204
TIMEOUT = 3
MAX = 32768
DIR = "/run/ravine"
DEST = "/run/ravine/secrets.env"
LINE = re.compile(r"^([A-Z_][A-Z0-9_]*)=(ravine-secret-[0-9a-f]{16})$")


def fetch():
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    try:
        s.settimeout(TIMEOUT)
        s.connect((HOST_CID, PORT))
        buf = bytearray()
        while len(buf) < MAX:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
        return bytes(buf)
    finally:
        s.close()


def main(argv):
    export_stdout = len(argv) >= 2 and argv[1] == "--export"
    try:
        raw = fetch()
    except OSError:
        return 1 if export_stdout else 0
    lines = []
    for entry in raw.decode("ascii", errors="ignore").splitlines():
        m = LINE.match(entry.strip())
        if m:
            lines.append(f"export {m.group(1)}='{m.group(2)}'\n")
    content = "".join(lines).encode("ascii")
    if export_stdout:
        sys.stdout.buffer.write(content)
        return 0
    try:
        os.makedirs(DIR, mode=0o755, exist_ok=True)
        tmp = f"{DEST}.tmp.{os.getpid()}"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
        try:
            os.write(fd, content)
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp, DEST)
    except OSError:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
S
cat > /usr/local/bin/ravine-run <<'R'
#!/bin/sh
# Minimal run-launch wrapper recognized by Ravine's kernel exec probe (`procs.zig`):
#   /usr/local/bin/ravine-run --token <TOKEN> <NAME> <command> [args...]
if [ "$1" = "--token" ] && [ $# -ge 4 ]; then
  shift 3
  exec "$@"
fi
echo "usage: ravine-run --token <token> <name> <command> [args...]" >&2
exit 2
R
chmod 755 /usr/local/bin/ravine-run

chmod 755 /usr/local/bin/ravine-env-sync
cat > /etc/systemd/system/ravine-env-sync.service <<'U'
[Unit]
Description=Sync attached secret placeholder environment variables from Ravine
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target ssh.service sshd-vsock.socket shutdown.target
Conflicts=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=10
ExecStart=/usr/local/bin/ravine-env-sync
NoNewPrivileges=yes
[Install]
WantedBy=sysinit.target
U

# Opens, on this computer's loopback, each port of the Mac the user granted this computer, and
# passes what connects there to the Mac. Every 2 s it reads the granted ports from the Mac's vsock
# port 2207 (one decimal per line, until the Mac closes; anything that is not a port from 1024 to
# 65535 is ignored, as are all past eight), listens on 127.0.0.1 and ::1 at each one, and stops
# listening at the ones no longer listed. A connection is passed to the Mac's vsock port 2206 with
# the frame RVHS and the port in two bytes first, then both ways until either side closes. The Mac
# decides every call: this is a convenience, and a port it does not grant is closed there. A port
# some program of this computer holds is skipped, and tried again at the next read.
cat > /usr/local/sbin/ravine-mac-services <<'S'
#!/usr/bin/python3 -I
import select
import socket
import struct
import sys
import threading
import time

HOST_CID = 2
LIST_PORT = 2207
SERVICE_PORT = 2206
POLL = 2.0
LIST_TIMEOUT = 2.0
CONNECT_TIMEOUT = 5.0
LIST_MAX = 4096
PORTS_MAX = 8
PORT_MIN = 1024
CONNECTIONS_MAX = 64
# Seconds a guest has, once the Mac ended the call, to send the rest of its request and close.
LINGER = 2.0
CHUNK = 65536
LOOPBACKS = ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1"))


def parse_ports(data):
    ports = []
    for line in data.split(b"\n"):
        line = line.strip()
        if not (1 <= len(line) <= 5 and line.isdigit() and line[:1] != b"0"):
            continue
        port = int(line)
        if PORT_MIN <= port <= 65535 and port not in ports:
            ports.append(port)
        if len(ports) == PORTS_MAX:
            break
    return ports


def vsock_connect(port, timeout):
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout)
        s.connect((HOST_CID, port))
    except BaseException:
        s.close()
        raise
    return s


def fetch_ports():
    deadline = time.monotonic() + LIST_TIMEOUT
    s = vsock_connect(LIST_PORT, LIST_TIMEOUT)
    try:
        buf = bytearray()
        while len(buf) < LIST_MAX:
            left = deadline - time.monotonic()
            if left <= 0:
                break
            s.settimeout(left)
            chunk = s.recv(LIST_MAX - len(buf))
            if not chunk:
                break
            buf += chunk
        return parse_ports(bytes(buf))
    finally:
        s.close()


def dial_mac(port):
    s = vsock_connect(SERVICE_PORT, CONNECT_TIMEOUT)
    try:
        s.settimeout(CONNECT_TIMEOUT)
        s.sendall(b"RVHS" + struct.pack(">H", port))
        s.settimeout(None)
    except BaseException:
        s.close()
        raise
    return s


def listen(family, host, port):
    s = socket.socket(family, socket.SOCK_STREAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if family == socket.AF_INET6:
            s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        s.bind((host, port))
        s.listen(16)
        s.setblocking(False)
    except OSError:
        s.close()
        return None
    return s


def end(*ends):
    for s in ends:
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def pump(src, dst, drops):
    # Passes on what `src` says until its end, and that end as the end of what `dst` hears only: a
    # guest that shuts its write half after its request still reads the whole reply. A side that
    # fails ends both.
    taken = True
    try:
        while True:
            chunk = src.recv(CHUNK)
            if not chunk:
                break
            if not taken:
                continue
            try:
                dst.sendall(chunk)
            except OSError:
                if not drops:
                    raise
                # The Mac takes no more of the request. The other way passes its answer on; until
                # then the rest is read and dropped, so that a guest that sends all before it reads
                # comes to the answer.
                taken = False
    except OSError:
        end(src, dst)
        return
    try:
        dst.shutdown(socket.SHUT_WR)
    except OSError:
        pass


def forward(conn, port, slots):
    up = None
    try:
        conn.setblocking(True)
        up = dial_mac(port)
        request = threading.Thread(target=pump, args=(conn, up, True), daemon=True)
        request.start()
        pump(up, conn, False)
        # The Mac's end (an idle limit, a refusal, a cut) ends the call. A guest still sending has a
        # moment to send the rest, which is dropped: a socket closed with some of it unread resets
        # the guest's, and may take the answer with it. No longer, so that a guest that keeps its
        # socket open never holds one of the forwarder's slots.
        end(up)
        request.join(LINGER)
        end(conn)
        request.join()
    except OSError:
        pass
    finally:
        if up is not None:
            up.close()
        conn.close()
        slots.release()


def accept(listener, port, slots):
    try:
        conn, _ = listener.accept()
    except OSError:
        return
    if not slots.acquire(blocking=False):
        conn.close()
        return
    try:
        threading.Thread(target=forward, args=(conn, port, slots), daemon=True).start()
    except (RuntimeError, OSError):
        slots.release()
        conn.close()


def main():
    slots = threading.BoundedSemaphore(CONNECTIONS_MAX)
    listeners = {}
    next_read = 0.0
    while True:
        now = time.monotonic()
        if now >= next_read:
            next_read = now + POLL
            try:
                granted = fetch_ports()
            except OSError:
                # No answer says nothing about the grants: what is open stays so, and the Mac
                # closes whatever it does not grant.
                granted = None
            if granted is not None:
                for key in [k for k in listeners if k[0] not in granted]:
                    listeners.pop(key).close()
                for port in granted:
                    for family, host in LOOPBACKS:
                        if (port, family) not in listeners:
                            s = listen(family, host, port)
                            if s is not None:
                                listeners[(port, family)] = s
        by_socket = {s: k[0] for k, s in listeners.items()}
        wait = max(0.0, next_read - time.monotonic())
        if not by_socket:
            time.sleep(wait)
            continue
        ready, _, _ = select.select(list(by_socket), [], [], wait)
        for s in ready:
            accept(s, by_socket[s], slots)


if __name__ == "__main__":
    sys.exit(main())
S
chmod 755 /usr/local/sbin/ravine-mac-services
cat > /etc/systemd/system/ravine-mac-services.service <<'U'
[Unit]
Description=Ports of the Mac that were granted to this computer, on its loopback
After=network.target
[Service]
ExecStart=/usr/local/sbin/ravine-mac-services
Restart=always
RestartSec=1
User=nobody
Group=nogroup
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
U

# The environment of every login and every program started over SSH: the BROWSER command, the
# system's certificate bundle (which holds the computer's CA once installed) for Node.js, Python
# and curl, and the computer's attached secret placeholders synced from host vsock port 2204.
set_env() {
  { grep -v "^$1=" /etc/environment 2> /dev/null || true; echo "$1=$2"; } > /etc/environment.ravine
  chmod 644 /etc/environment.ravine
  mv /etc/environment.ravine /etc/environment
}
bundle=/etc/ssl/certs/ca-certificates.crt
set_env BROWSER /usr/local/bin/ravine-browser
set_env NODE_EXTRA_CA_CERTS "$bundle"
set_env SSL_CERT_FILE "$bundle"
set_env REQUESTS_CA_BUNDLE "$bundle"
set_env BASH_ENV /etc/profile.d/ravine.sh
cat > /etc/profile.d/ravine.sh <<P
export BROWSER=/usr/local/bin/ravine-browser
export NODE_EXTRA_CA_CERTS=$bundle
export SSL_CERT_FILE=$bundle
export REQUESTS_CA_BUNDLE=$bundle
if _ravine_env="\$(/usr/local/bin/ravine-env-sync --export 2>/dev/null)"; then
  [ -n "\$_ravine_env" ] && eval "\$_ravine_env"
elif [ -r /run/ravine/secrets.env ]; then
  . /run/ravine/secrets.env
fi
unset _ravine_env
P
chmod 644 /etc/profile.d/ravine.sh

# Ubuntu's bash reads ~/.bashrc (not BASH_ENV) for non-interactive remote SSH commands, and
# Debian's default ~/.bashrc returns early when non-interactive. Prepend /etc/profile.d/ravine.sh
# before that guard so `ssh <computer> '<cmd>'` sees live attached secret placeholders too.
for rc in /home/ravine/.bashrc /etc/skel/.bashrc /root/.bashrc; do
  python3 -c '
import errno, os, stat, sys
dst = sys.argv[1]
parent = os.path.dirname(dst)
base = os.path.basename(dst)
try:
    dir_fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
except OSError as e:
    if e.errno in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR):
        sys.exit(0)
    raise
try:
    try:
        fd = os.open(base, os.O_RDWR | os.O_NOFOLLOW, dir_fd=dir_fd)
    except OSError as e:
        if e.errno in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR, errno.EISDIR):
            sys.exit(0)
        raise
finally:
    os.close(dir_fd)
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
        sys.exit(0)
    chunks = []
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        chunks.append(chunk)
    data = b"".join(chunks)
    if b"/etc/profile.d/ravine.sh" in data:
        sys.exit(0)
    out = b"[ -r /etc/profile.d/ravine.sh ] && . /etc/profile.d/ravine.sh\n" + data
    os.lseek(fd, 0, os.SEEK_SET)
    os.ftruncate(fd, 0)
    view = memoryview(out)
    while view:
        view = view[os.write(fd, view):]
finally:
    os.close(fd)
' "$rc"
done

systemctl daemon-reload
systemctl enable ravine-callback.service ravine-ports.service ravine-ca-install.service ravine-env-sync.service ravine-mac-services.service > /dev/null 2>&1
systemctl is-enabled sshd-vsock.socket ravine-fork-identity.service ravine-callback.service ravine-ports.service ravine-ca-install.service ravine-env-sync.service ravine-mac-services.service
echo setup-done
