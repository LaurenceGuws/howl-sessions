#!/usr/bin/bash
# Exercise the exact artifacts through an owner-private socket and an owned route.
set -euo pipefail

server=$1 cli=$2
mkdir -p .zig-cache
fixture_dir=$(mktemp -d .zig-cache/session-smoke.XXXXXXXX)
pid=
alpha=
beta=
driver=
watcher=
cleanup() {
    local job
    for job in "$watcher" "$driver" "$alpha" "$beta" "$pid"; do
        if [[ -n $job ]]; then
            kill -TERM "$job" 2>/dev/null || :
            wait "$job" || :
        fi
    done
    rm -f -- "$fixture_dir/private/session.sock" "$fixture_dir/config.lua" "$fixture_dir/client/howl-sessions/config.lua"
    rm -f -- "$fixture_dir/alpha.log" "$fixture_dir/beta.log" "$fixture_dir/drive.log" "$fixture_dir/watch.log" "$fixture_dir/input" "$fixture_dir/child" "$fixture_dir/child.off" \
        "$fixture_dir/private/howl-sessions/.server.sock" "$fixture_dir/private/howl-sessions/beta.sock"
    rmdir -- "$fixture_dir/private/howl-sessions" 2>/dev/null || :
    rmdir -- "$fixture_dir/client/howl-sessions" "$fixture_dir/client" "$fixture_dir/private" "$fixture_dir"
}
trap cleanup EXIT
mkdir -m 700 "$fixture_dir/private"
export XDG_CONFIG_HOME="$PWD/$fixture_dir/client"
mkdir -p "$XDG_CONFIG_HOME/howl-sessions"
client_config="$XDG_CONFIG_HOME/howl-sessions/config.lua"

# Keep the AF_UNIX pathname short even in deeply nested checkouts.
exec {dir_fd}<"$fixture_dir"
socket="/proc/$BASHPID/fd/$dir_fd/private/session.sock"
printf 'return {listen={socket="%s"}}\n' "$socket" > "$fixture_dir/config.lua"

coproc fixture {
    exec timeout -k 3 15 "$server" --config "$fixture_dir/config.lua" -- \
        /usr/bin/bash --noprofile --norc -c 'IFS= read -r word; [[ $word == done ]] && exit 7; exit 9'
}
pid=$fixture_PID
read -r -t 5 listening endpoint <&"${fixture[0]}"
[[ $listening == listening && $endpoint == "unix:$socket" && -S $socket ]]
[[ $(stat -c '%a:%u' "$socket") == "600:$UID" ]]
printf 'return {servers={office="unix://%s"}}\n' "$socket" > "$client_config"
[[ $("$cli" ls office --config "$client_config") == $'default\n  1\tterm1' ]]
output=$(timeout 5 "$cli" attach office --terminal 1 --input $'done\n')
[[ $output == *"input queued"* ]]
status=0
wait "$pid" || status=$?
pid=
[[ $status == 7 && ! -e $socket ]]

printf '%s\n' 'return {listen={host="127.0.0.1",port=0}}' > "$fixture_dir/config.lua"
coproc routed_fixture {
    exec timeout -k 3 15 "$server" --config "$fixture_dir/config.lua" -- \
        /usr/bin/bash --noprofile --norc -c 'IFS= read -r word; [[ $word == routed ]] && exit 8; exit 9'
}
pid=$routed_fixture_PID
read -r -t 5 listening endpoint <&"${routed_fixture[0]}"
[[ $listening == listening && $endpoint == 127.0.0.1:* ]]
port="${endpoint##*:}"

# The TCP development endpoint must not accept the named Unix stop hello.
exec {dev_fd}<>"/dev/tcp/127.0.0.1/$port"
printf 'HS\x07\x0a' >&"$dev_fd"
status=0
IFS= read -r -N 4 -t 2 wrong_receipt <&"$dev_fd" 2>/dev/null || status=$?
[[ $status == 1 && -z $wrong_receipt ]]
exec {dev_fd}>&-

exec {dev_fd}<>"/dev/tcp/127.0.0.1/$port"
padding=$(printf '%130s' '')
printf 'HS\x07\x11\x04\x07default%b' "${padding// /\\000}" >&"$dev_fd"
status=0
IFS= read -r -N 1 -t 2 wrong_receipt <&"$dev_fd" 2>/dev/null || status=$?
[[ $status == 1 && -z $wrong_receipt ]]
exec {dev_fd}>&-

printf 'return {servers={lab="tcp://127.0.0.1:%s"}}\n' "$port" > "$client_config"
[[ $("$cli" ls lab) == $'default\n  1\tterm1' ]]

status=0
output=$(timeout 5 "$cli" ls unknown 2>&1) || status=$?
[[ $status == 1 && $output == *"unknown server in client Lua config"* ]]
output=$(timeout 5 "$cli" attach lab --input $'routed\n')
[[ $output == *"input queued"* ]]
status=0
wait "$pid" || status=$?
pid=
[[ $status == 8 ]]

pid=
export XDG_RUNTIME_DIR="/proc/$BASHPID/fd/$dir_fd/private"
status=0
output=$("$cli" ls 2>&1) || status=$?
[[ $status == 1 && $output == *"local private server is not available"* ]]
status=0
output=$("$cli" attach 2>&1) || status=$?
[[ $status == 1 && $output == *"local private server is not available"* ]]
status=0
output=$("$cli" session terminal new default 2>&1) || status=$?
[[ $status == 1 && $output == *"local private server is not available"* ]]
printf 'return {servers={beta="unix://%s/howl-sessions/beta.sock"}}\n' "$XDG_RUNTIME_DIR" > "$client_config"
terminal_program='/usr/bin/stty -echo; printf "\033]2;%s title\007%s pid=%s ready\n" "$1" "$1" "$BASHPID"; while IFS= read -r line; do case "$line" in finish) exit 9;; title-only) printf "\033]2;%s updated\007" "$1";; *) printf "%s pid=%s value=%s\n" "$1" "$BASHPID" "$line";; esac; done'
timeout -k 3 30 "$server" --label Build -- /usr/bin/bash --noprofile --norc -c "$terminal_program" _ alpha >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
timeout -k 3 30 "$server" --name beta -- /usr/bin/bash --noprofile --norc -c "$terminal_program" _ beta >"$fixture_dir/beta.log" 2>&1 &
beta=$!

wait_for_text() {
    local path=$1 pattern=$2
    local walk
    for ((walk=0; walk<120; walk++)); do
        if grep -Eq -- "$pattern" "$path" 2>/dev/null; then return; fi
        sleep .025
    done
    sed -n '1,16p' "$path" >&2
    return 1
}
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
wait_for_text "$fixture_dir/beta.log" '^listening unix:'
[[ $("$cli" ls) == $'default\n  1\t1 · Build' ]]
[[ $(stat -c '%a:%u' "$XDG_RUNTIME_DIR/howl-sessions") == "700:$UID" ]]
[[ $(stat -c '%a:%u' "$XDG_RUNTIME_DIR/howl-sessions/.server.sock") == "600:$UID" ]]

status=0
output=$("$server" --name beta -- /path/that/must/not/start 2>&1) || status=$?
[[ $status == 1 && $output == *"pathname already exists"* ]]
status=0
output=$("$server" --name ../escape -- /path/that/must/not/start 2>&1) || status=$?
[[ $status == 2 && $output == *"character local name"* ]]

mkfifo -- "$fixture_dir/input"
exec {drive_input}<>"$fixture_dir/input"
"$cli" attach --terminal 1 --drive <&"$drive_input" >"$fixture_dir/drive.log" 2>&1 &
driver=$!
wait_for_text "$fixture_dir/drive.log" 'alpha pid=[0-9]+ ready'
alpha_identity=$(grep -Eo 'alpha pid=[0-9]+' "$fixture_dir/drive.log" | head -1)
printf '%s\n' first >&"$drive_input"
wait_for_text "$fixture_dir/drive.log" 'alpha pid=[0-9]+ value=first'
# A missing ID must refuse before either binding or forwarding input, even
# while the default terminal is being driven.
for mode in once watch drive resize; do
    case "$mode" in
        once) args=(--input $'must-not-land\n');;
        watch) args=(--watch);;
        drive) args=(--drive);;
        resize) args=(--resize 30x100);;
    esac
    status=0
    output=$(timeout 5 "$cli" attach --terminal 2 "${args[@]}" </dev/null 2>&1) || status=$?
    [[ $status == 1 && $output == *"terminal ID not found"* && $output != *"attachment "* ]]
done
for invalid in 0 term1 1_0 18446744073709551616; do
    status=0
    output=$("$cli" attach --terminal "$invalid" 2>&1) || status=$?
    [[ $status == 2 && $output == *"nonzero decimal ID"* ]]
done
printf '%s\n' still-driving >&"$drive_input"
wait_for_text "$fixture_dir/drive.log" 'alpha pid=[0-9]+ value=still-driving'
if grep -q 'must-not-land' "$fixture_dir/drive.log"; then exit 1; fi

[[ $("$cli" ls) == $'default\n  1\t1 · Build' ]]
# Inventory uses a separate connection while drive owns the terminal.
[[ $("$cli" ls) == $'default\n  1\t1 · Build' ]]
[[ $("$cli" ls) == $'default\n  1\t1 · Build' ]]

for ((tries=0;tries<120;tries++)); do
    output=$("$cli" ls beta)
    if [[ $output == $'beta\n  1\t1 · beta title' ]]; then break; fi
    sleep .025
done
[[ $output == $'beta\n  1\t1 · beta title' ]]
"$cli" attach beta --input $'title-only\n' >/dev/null
for ((tries=0;tries<120;tries++)); do
    output=$("$cli" ls beta)
    if [[ $output == $'beta\n  1\t1 · beta updated' ]]; then break; fi
    sleep .025
done
[[ $output == $'beta\n  1\t1 · beta updated' ]]


kill -TERM "$driver"
status=0
wait "$driver" || status=$?
driver=
[[ $status == 143 ]]
output=$(timeout 5 "$cli" attach --terminal 1)
[[ $output == *"$alpha_identity value=still-driving"* && $output != *"beta pid="* ]]

"$cli" attach --terminal 1 --watch >"$fixture_dir/drive.log" 2>&1 &
driver=$!
wait_for_text "$fixture_dir/drive.log" 'alpha pid=[0-9]+ value=still-driving'
[[ $("$cli" stop) == 'local server: stop accepted' ]]
wait "$alpha"
alpha=
wait "$driver"
driver=
[[ ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
status=0
output=$("$cli" ls 2>&1) || status=$?
[[ $status == 1 && $output == *"local private server is not available"* ]]
[[ $("$cli" ls beta) == $'beta\n  1\t1 · beta updated' ]]
output=$(timeout 5 "$cli" attach beta --input $'finish\n')
[[ $output == *"beta pid="* && $output == *"input queued"* ]]
status=0
wait "$beta" || status=$?
beta=
[[ $status == 9 ]]
status=0
output=$("$cli" ls beta 2>&1) || status=$?
[[ $status == 1 && $output == *"could not connect to the selected server"* ]]
exec {drive_input}>&-
echo 'two selected servers, not a local scan; lifecycle and inventory: same child on reattach, shared label, VT title-only change, peer survives stop'

# One private server owns both PTYs; the same program has a distinct PID
# and canonical screen in each. Drive one and watch the other concurrently.
status=0
output=$("$server" --terminals 17 -- /path/that/must/not/start 2>&1) || status=$?
[[ $status == 2 && $output == *"between 1 and 16"* ]]
[[ ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
timeout -k 3 30 "$server" --terminals 2 -- /usr/bin/bash --noprofile --norc -c \
    '/usr/bin/stty -echo; printf "pid=%s ready\n" "$BASHPID"; while IFS= read -r line; do case "$line" in finish) printf "pid=%s final\n" "$BASHPID"; exit 11;; *) printf "pid=%s value=%s\n" "$BASHPID" "$line";; esac; done' >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
[[ $("$cli" ls) == $'default\n  1\tterm1\n  2\tterm2' ]]
exec {drive_input}<>"$fixture_dir/input"
"$cli" attach --terminal 1 --drive <&"$drive_input" >"$fixture_dir/drive.log" 2>&1 &
driver=$!
"$cli" attach --terminal 2 --watch >"$fixture_dir/watch.log" 2>&1 &
watcher=$!
wait_for_text "$fixture_dir/drive.log" 'pid=[0-9]+ ready'
wait_for_text "$fixture_dir/watch.log" 'pid=[0-9]+ ready'
first=$(grep -m1 -Eo 'pid=[0-9]+' "$fixture_dir/drive.log")
second=$(grep -m1 -Eo 'pid=[0-9]+' "$fixture_dir/watch.log")
[[ "$first" != "$second" ]]
printf '%s\n' first-only >&"$drive_input"
wait_for_text "$fixture_dir/drive.log" "$first value=first-only"
if grep -q 'first-only' "$fixture_dir/watch.log"; then exit 1; fi
printf '%s\n' finish >&"$drive_input"
wait "$driver"
driver=
wait_for_text "$fixture_dir/drive.log" "$first final"
for ((tries=0;tries<120;tries++)); do
    output=$("$cli" ls)
    if [[ $output == $'default\n  2\tterm1' ]]; then break; fi
    sleep .025
done
[[ $output == $'default\n  2\tterm1' ]]
kill -0 "$watcher"
status=0
output=$(timeout 5 "$cli" attach --terminal 1 --input $'must-not-land\n' 2>&1) || status=$?
[[ $status == 1 && $output == *"terminal ID not found"* ]]
kill -TERM "$watcher"
status=0
wait "$watcher" || status=$?
watcher=
[[ $status == 143 ]]
output=$(timeout 5 "$cli" attach --terminal 2 --input $'second-only\n')
[[ $output == *"$second ready"* && $output == *"input queued"* ]]
for ((tries=0;tries<120;tries++)); do
    output=$(timeout 5 "$cli" attach)
    if [[ $output == *"$second value=second-only"* ]]; then break; fi
    sleep .025
done
[[ $output == *"$second value=second-only"* ]]
"$cli" attach --terminal 2 --input $'finish\n' >/dev/null
status=0
wait "$alpha" || status=$?
alpha=
[[ $status == 11 && ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
exec {drive_input}>&-
echo 'one server, two distinct PTYs; simultaneous drive/watch, final frame drained, ID 2 survived as term1'

status=0
timeout -k 1 5 "$server" --terminals 2 -- /usr/bin/bash --noprofile --norc -c 'exit 17' >"$fixture_dir/alpha.log" 2>&1 || status=$?
[[ $status == 17 && ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
echo 'two immediate child exits: exit status preserved and socket removed'

# Open terminals on the running default server, without supplying any argv
# from the client. An executable with a missing interpreter forces exec to fail.
cat >"$fixture_dir/child" <<'CHILD'
#!/usr/bin/bash
/usr/bin/stty -echo
while IFS=$' \t' read -r key value; do
    if [[ $key == SigBlk: ]]; then
        printf 'pid=%s mask=%s ready\n' "$BASHPID" "$value"
        break
    fi
done <"/proc/$BASHPID/status"
while IFS= read -r line; do
    if [[ $line == finish ]]; then exit 12; fi
    printf 'pid=%s value=%s\n' "$BASHPID" "$line"
done
CHILD
chmod 700 "$fixture_dir/child"
timeout -k 3 30 "$server" -- "$PWD/$fixture_dir/child" >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
exec {drive_input}<>"$fixture_dir/input"
"$cli" attach --terminal 1 --drive <&"$drive_input" >"$fixture_dir/drive.log" 2>&1 &
driver=$!
wait_for_text "$fixture_dir/drive.log" 'pid=[0-9]+ mask=[0-9a-f]+ ready'
first=$(grep -m1 -Eo 'pid=[0-9]+' "$fixture_dir/drive.log")
mask=$(grep -m1 -Eo 'mask=[0-9a-f]+' "$fixture_dir/drive.log")
[[ $("$cli" session terminal new default) == 2 ]]
[[ $("$cli" ls) == $'default\n  1\tterm1\n  2\tterm2' ]]
"$cli" attach --terminal 2 --watch >"$fixture_dir/watch.log" 2>&1 &
watcher=$!
wait_for_text "$fixture_dir/watch.log" "pid=[0-9]+ $mask ready"
second=$(grep -m1 -Eo 'pid=[0-9]+' "$fixture_dir/watch.log")
[[ "$first" != "$second" ]]
kill -TERM "$watcher"
status=0
wait "$watcher" || status=$?
watcher=
[[ $status == 143 ]]
"$cli" attach --terminal 2 --input $'finish\n' >/dev/null
for ((tries=0;tries<120;tries++)); do
    output=$("$cli" ls)
    if [[ $output == $'default\n  1\tterm1' ]]; then break; fi
    sleep .025
done
[[ $output == $'default\n  1\tterm1' ]]
mv -- "$fixture_dir/child" "$fixture_dir/child.off"
printf '#!/howl-sessions-smoke-no-such-interpreter\n' >"$fixture_dir/child"
chmod 700 "$fixture_dir/child"
status=0
output=$(timeout 5 "$cli" session terminal new default 2>&1) || status=$?
[[ $status == 1 && $output == *"no terminal created"* ]]
[[ $("$cli" ls) == $'default\n  1\tterm1' ]]
mv -- "$fixture_dir/child.off" "$fixture_dir/child"
[[ $("$cli" session terminal new default) == 3 ]]
[[ $("$cli" ls) == $'default\n  1\tterm1\n  3\tterm2' ]]
printf '%s\n' still-driving >&"$drive_input"
wait_for_text "$fixture_dir/drive.log" "$first value=still-driving"
[[ $("$cli" stop) == 'local server: stop accepted' ]]
wait "$alpha"
alpha=
wait "$driver"
driver=
[[ ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
exec {drive_input}>&-
echo 'local new: same startup command and mask, failed launch leaves peer and inventory intact, IDs not reused'

# The bound must be enforced on live requests, not just on startup flags.
timeout -k 3 30 "$server" --terminals 16 -- /usr/bin/bash --noprofile --norc -c 'IFS= read -r ignored' >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
status=0
output=$(timeout 5 "$cli" session terminal new default 2>&1) || status=$?
[[ $status == 1 && $output == *"terminal limit; no terminal created"* ]]
[[ $("$cli" ls | grep -c $'^  [0-9]*\t') == 16 ]]
[[ $("$cli" stop) == 'local server: stop accepted' ]]
wait "$alpha"
alpha=
[[ ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
echo 'creation refused at 16 live terminals'

timeout -k 3 30 "$server" -- /usr/bin/bash --noprofile --norc -c 'IFS= read -r ignored; exit 19' >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
[[ $("$cli" session ls) == default ]]
[[ $("$cli" session new work) == work ]]
[[ $("$cli" session ls) == $'default\nwork' ]]
status=0
output=$("$cli" session new work 2>&1) || status=$?
[[ $status == 1 && $output == *"already exists"* ]]
status=0
output=$("$cli" session rename default work 2>&1) || status=$?
[[ $status == 1 && $output == *"already exists"* ]]
status=0
output=$("$cli" session rm default 2>&1) || status=$?
[[ $status == 1 && $output == *"still has terminals"* ]]
[[ $("$cli" session rename default live) == live ]]
[[ $("$cli" ls) == $'live\n  1\tterm1\nwork' ]]
"$cli" attach --terminal 1 --input $'exit\n' >/dev/null
for ((tries=0;tries<120;tries++)); do
    output=$("$cli" session ls)
    if [[ $output == work ]]; then break; fi
    sleep .025
done
[[ $output == work ]]
[[ $("$cli" session rm work) == work ]]
status=0
wait "$alpha" || status=$?
alpha=
[[ $status == 19 && ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
echo 'session CRUD: conflicts refused, live session renamed, final empty-session removal acknowledged'

timeout -k 3 30 "$server" -- /usr/bin/bash --noprofile --norc -c "$terminal_program" _ scope >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
[[ $("$cli" session new work) == work ]]
[[ -z $("$cli" session terminal ls work) ]]
[[ $("$cli" session terminal new work) == 2 ]]
[[ $("$cli" session terminal rename work 2 Build) == 2 ]]
[[ $("$cli" session terminal ls work) == $'  2\t1 · Build' ]]
[[ $("$cli" ls) == *$'work\n  2\t1 · Build' ]]
status=0
output=$("$cli" session terminal rm default 2 2>&1) || status=$?
[[ $status == 1 && $output == *"not found in that session"* ]]
status=0
output=$("$cli" session terminal ls absent 2>&1) || status=$?
[[ $status == 1 && $output == *"session not found"* ]]
[[ $("$cli" session terminal rename work 2 '') == 2 ]]
for ((tries=0;tries<120;tries++)); do
    output=$("$cli" session terminal ls work)
    if [[ $output == $'  2\t1 · scope title' ]]; then break; fi
    sleep .025
done
[[ $output == $'  2\t1 · scope title' ]]
"$cli" attach --terminal 2 --watch >"$fixture_dir/watch.log" 2>&1 &
watcher=$!
wait_for_text "$fixture_dir/watch.log" 'scope pid=[0-9]+ ready'
[[ $("$cli" session rename work studio) == studio ]]
kill -0 "$watcher"
[[ $("$cli" session terminal ls studio) == $'  2\t1 · scope title' ]]
[[ $("$cli" session terminal rm studio 2) == 2 ]]
wait "$watcher"
watcher=
[[ -z $("$cli" session terminal ls studio) ]]
[[ $("$cli" session rm studio) == studio ]]
status=0
output=$("$cli" attach --terminal 2 2>&1) || status=$?
[[ $status == 1 && $output == *"terminal ID not found"* ]]
output=$("$cli" attach --terminal 1 --input $'still-here\n')
[[ $output == *"input queued"* ]]
[[ $("$cli" stop) == 'local server: stop accepted' ]]
wait "$alpha"
alpha=
status=0
output=$("$cli" new 2>&1) || status=$?
[[ $status == 2 ]]
echo 'terminal CRUD: scoped reads and writes, rename/clear visible, isolated removal and retired top-level new'


# Use a real, disposable controlling PTY rather than touching Home's desktop.
timeout -k 3 30 "$server" -- /usr/bin/bash --noprofile --norc -c \
    '/usr/bin/stty raw -echo; printf "tty-ready\r\n"; while IFS= read -r -N 1 key; do case "$key" in X) exit 23;; S) printf "kernel:%s\r\n" "$(/usr/bin/stty size)";; *) printf "byte:%s\r\n" "$key";; esac; done' >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
python3 - "$cli" <<'PYTHON'
import os, pty, select, signal, sys, termios, time

def exercise(action, extra=(), expected=0):
    read_gate, write_gate = os.pipe()
    pid, fd = pty.fork()
    if pid == 0:
        os.close(write_gate)
        os.read(read_gate, 1)
        os.close(read_gate)
        os.environ["TERM"] = "xterm-256color"
        os.execv(sys.argv[1], [sys.argv[1], "attach", "--drive", *extra])
    os.close(read_gate)
    waited = False
    try:
        original = termios.tcgetattr(fd)
        termios.tcsetwinsize(fd, (27, 90))
        os.write(write_gate, b"x")
        deadline = time.monotonic() + 5
        output = bytearray()
        trace = bytearray()

        def expect(needle):
            nonlocal output
            while needle not in output:
                ready, _, _ = select.select([fd], [], [], max(0, deadline - time.monotonic()))
                assert ready, (needle, bytes(output))
                data = os.read(fd, 65536)
                trace.extend(data)
                output.extend(data)
            del output[:output.index(needle) + len(needle)]

        if action != "reject":
            expect(b"\x1b[?1049h")
            expect(b"tty-ready")
            assert not termios.tcgetattr(fd)[3] & (termios.ICANON | termios.ECHO | termios.ISIG)
            if action == "detach":
                expect(b"\x1b[27;1H")
                os.write(fd, b"S")
                expect(b"kernel:27 90")
                for cols in range(91, 105):
                    termios.tcsetwinsize(fd, (28, cols))
                expect(b"\x1b[28;1H")
                os.write(fd, b"S")
                expect(b"kernel:28 104")
                termios.tcsetwinsize(fd, (70, 160))
                expect(b"\x1b[25;1H")
                os.write(fd, b"S")
                expect(b"kernel:25 160")
                os.write(fd, b"A")
                expect(b"byte:A")
                os.write(fd, b"\x1d")
                os.write(fd, b"d")
            elif action == "signal":
                os.kill(pid, signal.SIGTERM)
            elif action == "child-exit":
                os.write(fd, b"X")
        while time.monotonic() < deadline:
            child, status = os.waitpid(pid, os.WNOHANG)
            if child:
                waited = True
                assert os.waitstatus_to_exitcode(status) == expected, (action, status)
                break
            time.sleep(0.01)
        assert waited, action
        assert termios.tcgetattr(fd) == original, action
        while select.select([fd], [], [], 0)[0]:
            try:
                data = os.read(fd, 65536)
            except OSError as error:
                if error.errno != 5:  # Linux EIO once the slave closes.
                    raise
                break
            if not data:
                break
            trace.extend(data)
        expected_screens = int(action != "reject")
        assert trace.count(b"\x1b[?1049h") == expected_screens, action
        assert trace.count(b"\x1b[?1049l") == expected_screens, action
        if expected_screens:
            assert b"\x1b[?1049l\x1b[?25h" in trace, action
            assert b"attachment " not in trace, action
    finally:
        if not waited:
            os.kill(pid, signal.SIGTERM)
            os.waitpid(pid, 0)
        os.close(write_gate)
        os.close(fd)

exercise("detach")
exercise("signal", expected=1)
exercise("reject", ("--terminal", "999"), expected=1)
exercise("child-exit")
PYTHON
status=0
wait "$alpha" || status=$?
alpha=
[[ $status == 23 && ! -e "$XDG_RUNTIME_DIR/howl-sessions/.server.sock" ]]
echo 'controlling PTY: alternate screen enters once, redraw and resize, leaves on detach/signal/exit'
