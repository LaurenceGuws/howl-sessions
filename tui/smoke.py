"""Exercise the two real PTYs without touching any existing session."""
import errno
import fcntl
import os
from pathlib import Path
import re
import select
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time


def win_size(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


class Host:
    def __init__(self, binary, env, *args, size=(45, 213)):
        self.master, self.slave = os.openpty()
        win_size(self.slave, *size)
        self.saved = termios.tcgetattr(self.slave)
        self.output = bytearray()
        try:
            self.process = subprocess.Popen(
                [binary, *args], env=env, stdin=self.slave,
                stdout=self.slave, stderr=self.slave, preexec_fn=self.child_tty,
            )
        except BaseException:
            os.close(self.master)
            os.close(self.slave)
            raise

    def child_tty(self):
        os.setsid()
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait(timeout=3)
        if self.master is not None:
            os.close(self.master)
        os.close(self.slave)

    def hangup(self):
        os.close(self.master)
        self.master = None

    def send(self, data):
        assert os.write(self.master, data) == len(data)

    def expect(self, pattern, start=0):
        deadline = time.monotonic() + 6
        while True:
            match = pattern.search(self.output, start) if isinstance(pattern, re.Pattern) else None
            if match:
                return match
            if isinstance(pattern, bytes) and self.output.find(pattern, start) >= 0:
                return
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.master], [], [], remaining)[0]:
                break
            try:
                chunk = os.read(self.master, 8192)
            except OSError as exc:
                if exc.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            self.output.extend(chunk)
            assert len(self.output) < 1024 * 1024
        raise AssertionError(f"missing {pattern!r}; tail={bytes(self.output[-512:])!r}")

    def leave(self, expected_status):
        self.expect(b"\x1b[?1049l\x1b[0 q\x1b[?25h")
        assert self.process.wait(timeout=5) == expected_status
        assert termios.tcgetattr(self.slave) == self.saved


def expect_screen_cells(host, rows, cols):
    start = len(host.output)
    host.send(
        b"stty raw -echo; printf '\\033[19t'; ok=1; IFS=';' read -r -d t -t 3 tag row col || ok=0; "
        b"stty sane; if [[ $ok == 1 && $tag == $'\\033[9' ]]; then printf 'SCREEN_%s=%s;%s\\n' CELLS \"$row\" \"$col\"; fi\n"
    )
    host.expect(f"SCREEN_CELLS={rows};{cols}".encode(), start=start)


def expect_corner(host, rows, cols):
    start = len(host.output)
    host.send(f"printf '\\033[2J\\033[{rows};{cols - 11}HEDGE_%s\\033[1;1H' WITNESS\n".encode())
    host.expect(f"\x1b[{rows};1H".encode() + b" " * (cols - 12) + b"EDGE_WITNESS", start=start)


def expect_paste(tui, env, run, private):
    assert run("session", "new", "paste").strip() == b"paste"
    assert run("term", "new", "-s", "paste").strip() == b"1"
    result = Path(private) / "paste-result"
    filename = shlex.quote(str(result))
    with Host(tui, env, "-s", "paste", "-t", "1") as host:
        host.expect(b"\x1b[?2004h")
        host.send(b"bind 'set enable-bracketed-paste on'; printf 'PASTE_%s\\n' READY\n")
        host.expect(b"PASTE_READY")
        text = (f"printf first > {filename}\n"
                f"printf second >> {filename}").encode()
        host.send(b"\x1b[20")
        host.send(b"0~" + text + b"\x1b[20")
        host.send(b"1~")
        host.expect(b"printf second >> ")
        assert not result.exists(), "paste executed before Enter"
        host.send(b"\r")
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if result.exists() and result.read_bytes() == b"firstsecond":
                break
            time.sleep(0.02)
        assert result.read_bytes() == b"firstsecond"
        host.send(b"bind 'set enable-bracketed-paste off'; printf 'REFUSAL_%s\\n' READY\n")
        host.expect(b"REFUSAL_READY")
        host.send(b"\x1b[200~" + f"printf unsafe >> {filename}\n".encode() + b"\x1b[201~")
        host.expect(b"paste not sent: the application has not enabled bracketed paste")
        host.leave(1)
    assert result.read_bytes() == b"firstsecond"
    assert run("term", "ls", "-s", "paste").strip().startswith(b"1")
    print("hs-tui: Bash Readline inserts multiline paste without execution; unbracketed application refused")


def expect_hangup_cleanup(server, hs, env, sock):
    assert not sock.exists()
    with Host(
        server, env, "--", "/usr/bin/bash", "--noprofile", "--norc", "-c",
        """printf 'HANGUP_CHILD=%s\n' "$$"; while IFS= read -r line; do :; done""",
    ) as foreground:
        foreground.expect(b"listening unix:")
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            view = subprocess.check_output([hs, "show", "-s", "default", "-t", "1"], env=env, timeout=5)
            child = re.search(rb"HANGUP_CHILD=([0-9]+)", view)
            if child:
                break
            time.sleep(0.02)
        assert child
        with os.fdopen(os.pidfd_open(int(child.group(1))), "rb") as pidfd:
            foreground.hangup()
            assert foreground.process.wait(timeout=5) == 128 + signal.SIGHUP
            assert select.select([pidfd], [], [], 3)[0], "Sessions child did not exit"
        assert not sock.exists()
    with Host(server, env) as next_server:
        next_server.expect(b"listening unix:")
        assert not subprocess.check_output([hs, "ls"], env=env, timeout=5).strip()
        assert b"stop accepted" in subprocess.check_output([hs, "stop"], env=env, timeout=5)
        assert next_server.process.wait(timeout=5) == 0
    assert not sock.exists()
    print("Sessions: real foreground PTY hangup reaps its child and leaves the same pathname reusable")


def expect_history(tui, env, run, private):
    assert run("session", "new", "history").strip() == b"history"
    assert run("term", "new", "-s", "history").strip() == b"1"
    gate = Path(private) / "print-gate"
    done = Path(private) / "print-done"
    with Host(tui, env, "-s", "history", "-t", "1") as host:
        host.expect(b"\x1b[?1049h")
        # A primary screen with no history stays live and keeps its keys.
        assert not run("scrollback", "get", "-s", "history", "-t", "1").strip()
        host.send(b"printf 'EMPTY_%s' READY; if IFS= read -rsN 4 key && [[ $key == $'\\e[5~' ]]; then printf 'EMPTY_%s\\n' PASS; fi\n")
        host.expect(b"EMPTY_READY")
        host.send(b"\x1b[5~")
        host.expect(b"EMPTY_PASS")
        assert b"History | " not in host.output
        host.send((
            "for n in {1..120}; do printf '\\033[31mHISTORY-%03d\\033[0m\\n' \"$n\"; done; "
            f"(while [[ ! -e {shlex.quote(str(gate))} ]]; do sleep .02; done; "
            f"printf 'LIVE_%s_HISTORY\\n' AFTER; : > {shlex.quote(str(done))}) &\n"
        ).encode())
        host.expect(b"\x1b[0;38;5;1mHISTORY-120")
        cursor = len(host.output)
        host.send(b"\x1b[5~")
        host.expect(b"\x1b[0;38;5;1mHISTORY-040", start=cursor)
        host.expect(b"History | 44 rows back", start=cursor)
        cursor = len(host.output)
        host.send(b"\x1b[5~")
        oldest = host.expect(re.compile(rb"History \| ([0-9]+) rows back"), start=cursor)
        older = int(oldest.group(1))
        assert older > 44
        cursor = len(host.output)
        host.send(b"\x1b[6~")
        host.expect(f"History | {older - 44} rows back".encode(), start=cursor)
        host.send(b"DO_NOT_SEND")
        gate.touch()
        deadline = time.monotonic() + 3
        while not done.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        assert done.exists(), "child output stalled while browsing"
        # Drain any last bytes of the staged history page, not live output.
        grace = time.monotonic() + 0.15
        while (remaining := grace - time.monotonic()) > 0 and select.select([host.master], [], [], remaining)[0]:
            host.output.extend(os.read(host.master, 8192))
        previous = len(host.output)
        assert b"LIVE_AFTER_HISTORY" not in host.output
        host.send(b"\x1b[6~")
        host.expect(b"LIVE_AFTER_HISTORY", start=previous)
        host.send(b"printf 'KEYS_%s\\n' LIVE\n")
        host.expect(b"KEYS_LIVE")
        assert b"DO_NOT_SEND" not in host.output
        gate = Path(private) / "alternate-gate"
        host.send((
            f"(while [[ ! -e {shlex.quote(str(gate))} ]]; do sleep .02; done; "
            "printf '\\033[?1049hALT_%s' READY) & "
            "if IFS= read -rsN 8 keys && [[ $keys == $'\\e[5~\\e[6~' ]]; "
            "then printf 'ALT_%s' KEYS; fi; printf '\\033[?1049lPRIMARY_%s\\n' BACK\n"
        ).encode())
        cursor = len(host.output)
        host.send(b"\x1b[5~")
        host.expect(b"History | ", start=cursor)
        # Enter alternate while the client is browsing, without input from it.
        gate.touch()
        cursor = len(host.output)
        host.expect(b"ALT_READY", start=cursor)
        cursor = len(host.output)
        host.send(b"\x1b[5~\x1b[6~")
        host.expect(b"ALT_KEYS", start=cursor)
        host.expect(b"PRIMARY_BACK", start=cursor)
        assert b"History | " not in host.output[cursor:]
        cursor = len(host.output)
        host.send(b"\x1b[5~")
        host.expect(b"History | ", start=cursor)
        cursor = len(host.output)
        host.send(b"\x1b")
        host.expect(b"PRIMARY_BACK", start=cursor)
        host.send(b"\x1dd")
        host.leave(0)
    print("hs-tui: direct styled history, empty history, and alternate-screen key routing passed")


def expect_workspace(tui, env, run, sock, private):
    config_dir = Path(env["XDG_CONFIG_HOME"]) / "howl-sessions"
    config_dir.mkdir(parents=True)
    (config_dir / "config.lua").write_text(
        f'return {{servers={{home="unix://{sock}", offline="unix://{Path(private) / "offline.sock"}"}}}}\n'
    )
    with Host(tui, env) as host:
        host.expect(b"No terminal attached")
        host.expect(b"2. home")
        host.expect(b"3. offline")
        host.expect(b"Choose a server number")
        assert host.output.count(b"\x1b[?1049h") == 1
        assert b"\x1b[?2004h" not in host.output
        host.send(b"3\n")
        host.expect(b"Server unavailable")
        cursor = len(host.output)
        host.send(b"2\n")
        host.expect(b"No sessions.", start=cursor)
        host.expect(b"Choose a terminal number", start=cursor)
        cursor = len(host.output)
        host.send(b"s picker\n")
        host.expect(b"  picker", start=cursor)
        host.expect(b"Choose a terminal number", start=cursor)
        cursor = len(host.output)
        host.send(b"t picker\n")
        host.expect(b"1. picker/1", start=cursor)
        host.expect(b"Choose a terminal number", start=cursor)
        host.send(b"1\n")
        host.expect(b"\x1b[?2004h")
        host.send(b"printf 'PICKER_%s\\n' LIVE\n")
        host.expect(b"PICKER_LIVE")
        cursor = len(host.output)
        host.send(b"\x1dd")
        host.expect(b"Choose a terminal number", start=cursor)
        cursor = len(host.output)
        host.send(b"b\n")
        host.expect(b"Choose a server number", start=cursor)
        assert b"\x1b[?1049l" not in host.output
        host.send(b"q\n")
        host.leave(0)
        assert host.output.count(b"\x1b[?1049h") == 1
        assert host.output.count(b"\x1b[?1049l") == 1
        assert termios.tcgetattr(host.slave) == host.saved
    assert b"PICKER_LIVE" in run("show", "-s", "picker", "-t", "1")
    run("term", "rm", "-s", "picker", "-t", "1")
    run("session", "rm", "picker")
    print("hs-tui: configured picker, offline recovery, direct creation, attachment and detach passed")


def main(server, hs, tui, nvim=None, yazi=None):
    Path(".zig-cache").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=Path(".zig-cache").resolve()) as private:
        env = dict(os.environ, XDG_RUNTIME_DIR=private, TERM="xterm-256color", INPUTRC="/dev/null")
        env["XDG_CONFIG_HOME"] = str(Path(private) / "config")
        sock = Path(private) / "howl-sessions" / ".server.sock"
        with Host(tui, env) as host:
            host.expect(b"No terminal attached")
            host.expect(b"Choose a server number")
            host.send(b"1\n")
            host.expect(b"Server unavailable")
            host.send(b"q\n")
            host.leave(0)
        with Host(tui, env) as host:
            host.expect(b"Choose a server number")
            host.send(b"\x03")
            host.leave(130)
        with subprocess.Popen(
            [server, "--terminals", "0", "--", "/usr/bin/bash", "--noprofile", "--norc", "-i"],
            env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ) as service:
            try:
                deadline = time.monotonic() + 5
                while not sock.exists() and service.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.02)
                assert sock.is_socket()
                def run(*args):
                    return subprocess.check_output([hs, *args], env=env, timeout=5)
                assert not run("ls").strip()
                expect_workspace(tui, env, run, sock, private)
                for name in ("first", "work"):
                    assert run("new", name).strip() == name.encode()
                    assert run("term", "new", "-s", name).strip() == b"1"
                pid_pattern = re.compile(rb"LOCAL_HOST_PID=([0-9]+)")
                with Host(tui, env, "-s", "work", "-t", "1", size=(65, 256)) as host:
                    host.expect(b"viewport exceeds 16384 cells")
                    assert host.process.wait(timeout=5) == 1
                    assert b"\x1b[?1049h" not in host.output
                    assert termios.tcgetattr(host.slave) == host.saved
                with Host(tui, env, "-s", "first", "-t", "1") as host:
                    host.expect(b"\x1b[?1049h")
                    host.send(b"printf 'SIBLING_%s=%s\\n' PID \"$$\"\n")
                    sibling = host.expect(re.compile(rb"SIBLING_PID=([0-9]+)")).group(1)
                    host.send(b"\x1dd")
                    host.leave(0)
                with Host(tui, env) as host:
                    host.expect(b"Choose a server number")
                    host.send(b"1\n")
                    host.expect(b"1. first/1")
                    host.expect(b"2. work/1")
                    host.expect(b"Choose a terminal number")
                    host.send(b"2\n")
                    host.expect(b"\x1b[?2004h")
                    host.send(b"printf 'LOCAL_HOST_%s=%s\\n' PID \"$$\"; stty size\n")
                    pid = host.expect(pid_pattern).group(1)
                    host.expect(b"45 213")
                    expect_screen_cells(host, 45, 213)
                    expect_corner(host, 45, 213)
                    host.send(b"bind 'set bell-style audible'; printf 'READLINE_%s\\n' READY\n")
                    host.expect(b"READLINE_READY")
                    host.send(b"\x7f" * 40)
                    host.send(b"printf 'AFTER_BELLS_%s\\n' READY\n")
                    host.expect(b"AFTER_BELLS_READY")
                    host.send(b"printf '\\033[0;7;38;5;42;48;2;18;52;86mSTYLE_%s \\033[0m\\n' READY\n")
                    host.expect(b"\x1b[0;7;38;5;42;48;2;18;52;86mSTYLE_READY ")
                    win_size(host.slave, 54, 240)
                    host.process.send_signal(signal.SIGWINCH)
                    host.send(b"stty size\n")
                    host.expect(b"54 240")
                    expect_screen_cells(host, 54, 240)
                    expect_corner(host, 54, 240)
                    win_size(host.slave, 65, 256)
                    host.process.send_signal(signal.SIGWINCH)
                    cursor = len(host.output)
                    host.expect(b"Attachment ended: viewport exceeds 16384 cells", start=cursor)
                    host.expect(b"Choose a terminal number", start=cursor)
                    host.send(b"q\n")
                    host.leave(0)
                with Host(tui, env, "-s", "work", "-t", "1") as host:
                    host.expect(b"EDGE_WITNESS")
                    host.send(b"printf 'LOCAL_HOST_%s=%s\\n' PID \"$$\"\n")
                    host.expect(b"LOCAL_HOST_PID=" + pid)
                    host.send(b"\x1d")
                    host.send(b"d")
                    host.leave(0)
                assert service.poll() is None
                assert run("term", "ls", "-s", "first").strip()
                idle = run("show", "-s", "first", "-t", "1")
                assert b"LOCAL_HOST_PID=" not in idle
                with Host(tui, env, "-s", "work", "-t", "1") as host:
                    host.expect(b"\x1b[?1049h")
                    host.expect(b"LOCAL_HOST_PID=" + pid)
                    cursor = len(host.output)
                    host.send(b"printf 'REJOINED_%s=%s\\n' PID \"$$\"\n")
                    host.expect(b"REJOINED_PID=" + pid, start=cursor)
                    host.process.send_signal(signal.SIGTERM)
                    host.leave(130)
                assert service.poll() is None
                assert b"REJOINED_PID=" + pid in run("show", "-s", "work", "-t", "1")
                if nvim is not None:
                    with Host(tui, env, "-s", "work", "-t", "1") as host:
                        host.expect(b"REJOINED_PID=" + pid)
                        host.send(
                            (
                                f"{shlex.quote(nvim)} --clean -n -i NONE"
                                " -c 'set termguicolors noruler guicursor=n-v:block-blinkon0,i:ver25-blinkon0'"
                                """ -c 'let g:clipboard = "osc52"'"""
                                " -c 'set clipboard=unnamedplus'"
                                " -c 'highlight Visual gui=reverse guifg=#123456 guibg=#654321'"
                                """ -c 'call setline(1, "STYLEUNSAVED")'"""
                                " -c 'normal! 0v3l'\n"
                            ).encode()
                        )
                        styled = b"\x1b[0;7;38;2;18;52;86;48;2;101;67;33mSTYL"
                        host.expect(styled)
                        host.expect(b"\x1b[2 q")
                        cursor = len(host.output)
                        host.send(b"\x1b")
                        host.expect(b"STYLEUNSAVED", start=cursor)
                        cursor = len(host.output)
                        host.send(b"i")
                        host.expect(b"\x1b[6 q", start=cursor)
                        cursor = len(host.output)
                        host.send(b"\x1b")
                        host.expect(b"\x1b[2 q", start=cursor)
                        cursor = len(host.output)
                        host.send(b"gv")
                        host.expect(styled, start=cursor)
                        cursor = len(host.output)
                        win_size(host.slave, 54, 240)
                        host.process.send_signal(signal.SIGWINCH)
                        host.expect(b"\x1b[54;1H", start=cursor)
                        host.send(b"\x1dd")
                        host.leave(0)
                    with Host(tui, env, "-s", "work", "-t", "1") as host:
                        host.expect(styled)
                        host.expect(b"EUNSAVED")
                        cursor = len(host.output)
                        host.send(b"ypiAFTER_CLIPBOARD\x1b")
                        host.expect(b"AFTER_CLIPBOARDSTYLEUNSAVED", start=cursor)
                        host.send(b"\x1dd")
                        host.leave(0)
                    print("hs-tui: real Neovim cursor mode switches, styling, resize, and clipboard-query regression passed")
                if yazi is not None:
                    fixture = Path(private) / "files"
                    fixture.mkdir()
                    (fixture / "YAZI_STARTUP_WITNESS.txt").touch()
                    assert run("session", "new", "files").strip() == b"files"
                    assert run("term", "new", "-s", "files").strip() == b"1"
                    with Host(tui, env, "-s", "files", "-t", "1") as host:
                        host.expect(b"\x1b[?1049h")
                        host.send((
                            "env " + " ".join(
                                f"XDG_{kind}_HOME={shlex.quote(str(Path(private) / kind.lower()))}"
                                for kind in ("CONFIG", "STATE", "CACHE", "DATA")
                            ) + f" {shlex.quote(yazi)} {shlex.quote(str(fixture))}; "
                            "printf 'YAZI_%s=%s\\n' EXIT \"$?\"\n"
                        ).encode())
                        host.expect(b"YAZI_STARTUP_WITNESS.txt")
                        host.send(b"q")
                        host.expect(b"YAZI_EXIT=0")
                        host.send(b"\x1dd")
                        host.leave(0)
                    print("hs-tui: real Yazi opened a fixture directory and exited; checking original sibling")
                with Host(tui, env, "-s", "first", "-t", "1") as host:
                    host.expect(b"SIBLING_PID=" + sibling)
                    host.send(b"printf 'SAME_SIBLING_%s=%s\\n' PID \"$$\"\n")
                    host.expect(b"SAME_SIBLING_PID=" + sibling)
                    host.send(b"\x1dd")
                    host.leave(0)
                expect_paste(tui, env, run, private)
                expect_history(tui, env, run, private)
                assert b"stop accepted" in run("stop")
                assert service.wait(timeout=5) == 0
            finally:
                if service.poll() is None:
                    service.terminate()
                    try:
                        service.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        service.kill()
                        service.wait(timeout=3)
        expect_hangup_cleanup(server, hs, env, sock)
    print("hs-tui: picker, scoped input, Readline bells, full-grid edges and resize, explicit oversized viewport refusal, sibling survival, detach/rejoin, and TTY restoration passed")


if __name__ == "__main__":
    main(*(str(Path(x).resolve()) for x in sys.argv[1:]))
