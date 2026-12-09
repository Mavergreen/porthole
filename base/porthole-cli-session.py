#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Run an app's CLI in one long-lived session per Mac terminal session.

Linux 1Password authorizes `op` per session (getsid) and names the session leader. Each `docker exec` from the Mac is a new
parent, so every call asked again. A native Mac CLI asks once per terminal window. Here each
Mac terminal session gets one parent in the container, kept until it has been idle a while.

    porthole-cli-session run KEY NAME PROG [ARG...]

KEY names the Mac terminal session and NAME is the process name the app shows for the
parent (the Mac terminal's name). The caller's stdin, stdout and stderr are handed to the
child itself, so bytes are never copied. Its exit status, or the signal that ended it,
becomes ours. Signals that would end the caller are passed on to the child.
"""

import ctypes
import ctypes.util
import fcntl
import json
import os
import re
import selectors
import signal
import socket
import struct
import sys
import time

# The session leader is what 1Password names in its prompt, by executable path. A copy of the
# interpreter under this name reads better than /usr/bin/python3.13.
LEADER = '/usr/local/libexec/porthole/Mac Terminal'
IDLE_SECONDS = 15 * 60   # outlasts 1Password's 10-minute authorization window
FORWARDED = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
KEY = re.compile(r'[A-Za-z0-9_.-]{1,64}')


def session_dir():
    path = os.path.join(os.environ.get('XDG_RUNTIME_DIR') or '/tmp', 'porthole-cli')
    os.makedirs(path, mode=0o700, exist_ok=True)
    if os.stat(path).st_uid != os.getuid():
        raise SystemExit(f'porthole-cli-session: {path} is not ours')
    return path


def warn(message):
    """To the system log: the parent's own stderr is /dev/null, so as never to hold the caller's."""
    try:
        import syslog
        syslog.syslog(syslog.LOG_WARNING, message)
    except Exception:
        pass


def set_process_name(name):
    libc = ctypes.util.find_library('c')
    if not libc or not hasattr(ctypes.CDLL(libc), 'prctl'):
        return
    ctypes.CDLL(libc).prctl(15, ctypes.c_char_p(name.encode()[:15]), 0, 0, 0)   # PR_SET_NAME


def send_message(conn, message, fds=()):
    data = json.dumps(message).encode()
    socket.send_fds(conn, [struct.pack('!I', len(data)) + data], list(fds))


def receive_message(conn, maxfds=0):
    header, fds, _flags, _addr = socket.recv_fds(conn, 4, maxfds)
    if len(header) < 4:
        for fd in fds:
            os.close(fd)
        return None, []
    (length,) = struct.unpack('!I', header)
    data = b''
    while len(data) < length:
        chunk = conn.recv(length - len(data))
        if not chunk:
            break
        data += chunk
    return json.loads(data), fds


def serve(listener, idle_seconds):
    """The parent: spawn each request's program as our child, report how it ended."""
    sel = selectors.DefaultSelector()
    listener.setblocking(False)
    sel.register(listener, selectors.EVENT_READ, 'accept')
    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_w, False)
    signal.set_wakeup_fd(wake_w)
    signal.signal(signal.SIGCHLD, lambda *_: None)
    sel.register(wake_r, selectors.EVENT_READ, 'child')
    children = {}          # pid -> connection
    idle_since = time.monotonic()
    while True:
        timeout = None if children else max(0.0, idle_since + idle_seconds - time.monotonic())
        events = sel.select(timeout)
        if not events and not children and time.monotonic() >= idle_since + idle_seconds:
            return
        for key, _mask in events:
            if key.data == 'accept':
                try:
                    conn, _ = listener.accept()
                except BlockingIOError:
                    continue
                conn.setblocking(True)
                request, fds = receive_message(conn, 3)
                if not request or len(fds) != 3:
                    for fd in fds:
                        os.close(fd)
                    conn.close()
                    continue
                pid = os.fork()
                if pid == 0:
                    signal.set_wakeup_fd(-1)
                    for sig in (signal.SIGCHLD, *FORWARDED):
                        signal.signal(sig, signal.SIG_DFL)
                    for target, fd in enumerate(fds):
                        os.dup2(fd, target)
                    os.closerange(3, os.sysconf('SC_OPEN_MAX'))
                    try:
                        os.chdir(request.get('cwd') or '/')
                    except OSError:
                        pass
                    argv = request['argv']
                    try:
                        os.execvpe(argv[0], argv, request['env'])
                    except OSError as error:
                        os.write(2, f'{argv[0]}: {error.strerror}\n'.encode())
                        os._exit(127)
                for fd in fds:
                    os.close(fd)
                children[pid] = conn
                sel.register(conn, selectors.EVENT_READ, pid)
            elif key.data == 'child':
                try:
                    os.read(wake_r, 4096)
                except BlockingIOError:
                    pass
                while children:
                    try:
                        pid, status = os.waitpid(-1, os.WNOHANG)
                    except ChildProcessError:
                        break
                    if pid == 0:
                        break
                    conn = children.pop(pid, None)
                    if conn is None:
                        continue
                    sel.unregister(conn)
                    result = ({'signal': os.WTERMSIG(status)} if os.WIFSIGNALED(status)
                              else {'exit': os.WEXITSTATUS(status)})
                    try:
                        send_message(conn, result)
                    except OSError:
                        pass
                    conn.close()
                if not children:
                    idle_since = time.monotonic()
            else:
                pid, conn = key.data, key.fileobj
                try:
                    data = conn.recv(4)
                except OSError:
                    data = b''
                if len(data) == 4:
                    with_signal = struct.unpack('!I', data)[0]
                    if with_signal in {int(s) for s in FORWARDED}:
                        os.kill(pid, with_signal)
                else:
                    # The caller went away, as a closed terminal would: hang the program up.
                    sel.unregister(conn)
                    os.kill(pid, signal.SIGHUP)


def start_parent(path, name, idle_seconds):
    """Bind the socket here, so the caller can connect at once, then start the parent: spawned
    afresh, never forked from here. By now the caller has tried to connect, and a process that
    may have threads (on macOS a failed connect can leave one a moment) must not fork: its child
    may deadlock, and Python 3.12+ warns."""
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    listener.bind(path)
    os.chmod(path, 0o600)
    listener.listen(16)
    # The parent must lead its own session and stay alive: 1Password identifies a caller by its
    # session (getsid) and names the session leader. A leader that exited (a double fork) makes
    # 1Password drop the connection. So the very process spawned leads the session: from its
    # first instruction where posix_spawn can say so (POSIX_SPAWN_SETSID: glibc 2.26+), so no
    # Ctrl-C or closed terminal of the caller's reaches it meanwhile; else it starts the session
    # itself, first thing in serve (older macOS, 10.9 here, has no POSIX_SPAWN_SETSID; 10.15+
    # has it, and CPython uses it where the running system does). Spawned, nothing of it is
    # ours to wait for: it outlives us. (posix_spawn and setsid= are Python 3.8+; this file's
    # floor is 3.9, for socket.send_fds and recv_fds.)
    args = [os.path.abspath(__file__), 'serve', str(listener.fileno()), path, name, str(idle_seconds)]
    leader = os.environ.get('PORTHOLE_CLI_SESSION_LEADER', LEADER)
    programs = ([leader] if os.access(leader, os.X_OK) else []) + [sys.executable]
    quiet = [(os.POSIX_SPAWN_OPEN, 0, os.devnull, os.O_RDWR, 0),
             (os.POSIX_SPAWN_DUP2, 0, 1), (os.POSIX_SPAWN_DUP2, 0, 2)]
    os.set_inheritable(listener.fileno(), True)
    try:
        for program in programs:
            try:
                try:
                    os.posix_spawn(program, [program] + args, os.environ, file_actions=quiet, setsid=True)
                except NotImplementedError:
                    os.posix_spawn(program, [program] + args, os.environ, file_actions=quiet)
                return
            except OSError:
                if program == programs[-1]:
                    raise
    finally:
        listener.close()


def serve_and_clean_up(listener, path, name, idle_seconds):
    set_process_name(name)
    try:
        serve(listener, idle_seconds)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def connect(path, name, idle_seconds):
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        conn.connect(path)
        return conn
    except (FileNotFoundError, ConnectionRefusedError):
        conn.close()
    with open(path + '.lock', 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            conn.connect(path)
            return conn
        except (FileNotFoundError, ConnectionRefusedError):
            conn.close()
        start_parent(path, name, idle_seconds)
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.connect(path)
        return conn


def run(key, name, argv):
    if not KEY.fullmatch(key):
        raise SystemExit('porthole-cli-session: invalid session key')
    idle = float(os.environ.get('PORTHOLE_CLI_SESSION_IDLE', IDLE_SECONDS))
    conn = connect(os.path.join(session_dir(), key + '.sock'), name, idle)
    send_message(conn, {'argv': argv, 'env': dict(os.environ), 'cwd': os.getcwd()}, (0, 1, 2))
    null = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(null, fd)   # the child holds them now; don't keep pipes open past its exit
    os.close(null)
    def forward(sig, _frame):
        try:
            conn.sendall(struct.pack('!I', sig))
        except OSError:
            pass
    for sig in FORWARDED:
        signal.signal(sig, forward)
    result, _ = receive_message(conn)
    if not result:
        return 1
    if 'signal' in result:
        sig = result['signal']
        signal.signal(sig, signal.SIG_DFL)
        os.kill(os.getpid(), sig)
        return 128 + sig
    return result['exit']


def main(args):
    if len(args) >= 4 and args[0] == 'run':
        return run(args[1], args[2], args[3:])
    if len(args) == 5 and args[0] == 'serve':
        try:
            os.setsid()   # the session's leader: see start_parent
        except PermissionError:
            if os.getsid(0) != os.getpid():   # not spawned leading it: a group leader can't
                warn('porthole-cli-session: the parent leads no session; 1Password may ask again')
        listener = socket.socket(fileno=int(args[1]))
        serve_and_clean_up(listener, args[2], args[3], float(args[4]))
        return 0
    print('usage: porthole-cli-session run KEY NAME PROG [ARG...]', file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
