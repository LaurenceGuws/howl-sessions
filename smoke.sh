#!/usr/bin/bash
# Use only disposable foreground servers and exact staged artifacts.
set -euo pipefail
server=$1 cli=$2
mkdir -p .zig-cache
fixture_dir=$(mktemp -d .zig-cache/session-smoke.XXXXXXXX)
alpha=
beta=
cleanup() {
    for job in "$alpha" "$beta"; do
        if [[ -n $job ]]; then
            kill -TERM "$job" 2>/dev/null || :
            wait "$job" || :
        fi
    done
    rm -f -- "$fixture_dir"/{alpha.log,beta.log,server.lua,child} "$fixture_dir/client/howl-sessions/config.lua"
    rmdir -- "$fixture_dir/client/howl-sessions" "$fixture_dir/client" "$fixture_dir/private/howl-sessions" "$fixture_dir/private" "$fixture_dir" 2>/dev/null || :
}
trap cleanup EXIT
mkdir -m 700 "$fixture_dir/private"
exec {dir_fd}<"$fixture_dir"
export XDG_RUNTIME_DIR="/proc/$BASHPID/fd/$dir_fd/private"
export XDG_CONFIG_HOME="$PWD/$fixture_dir/client"
mkdir -p "$XDG_CONFIG_HOME/howl-sessions"
client_config="$XDG_CONFIG_HOME/howl-sessions/config.lua"
socket="$XDG_RUNTIME_DIR/howl-sessions/.server.sock"
program='/usr/bin/stty -echo; printf "\033]2;%s title\007%s pid=%s ready\n" "$1" "$1" "$BASHPID"; while IFS= read -r line; do case "$line" in finish) exit 19;; history) for ((i=1;i<=310;i++)); do printf "history-%03d\n" "$i"; done; printf "scroll-ready\n";; alt) printf "\033[?1049halternate-ready";; primary) printf "\033[?1049l";; title) printf "\033]2;%s updated\007" "$1";; size) printf "kernel:%s\n" "$(/usr/bin/stty size)";; *) printf "pid=%s value=%s\n" "$BASHPID" "$line";; esac; done'

wait_for_text() {
    local path=$1 pattern=$2 attempt
    for ((attempt=0; attempt<120; attempt++)); do
        if grep -Eq -- "$pattern" "$path" 2>/dev/null; then return; fi
        sleep .025
    done
    sed -n '1,16p' "$path" >&2
    return 1
}

expect_view() {
    local needle=$1
    shift
    local attempt view
    for ((attempt=0; attempt<120; attempt++)); do
        view=$(timeout 5 "$cli" show "$@")
        if [[ $view == *"$needle"* ]]; then
            printf '%s\n' "$view"
            return
        fi
        sleep .025
    done
    printf '%s\n' "$view" >&2
    return 1
}

status=0
output=$("$cli" show -s default -t 1 2>&1) || status=$?
[[ $status == 1 && $output == *"local private server is not available"* ]]
status=0
output=$("$cli" attach --drive 2>&1) || status=$?
[[ $status == 2 && $output == *"unknown command"* ]]

status=0
output=$("$cli" ls -s work 2>&1) || status=$?
[[ $status == 2 && $output == *"unknown option"* ]]
status=0
output=$("$cli" term new 2>&1) || status=$?
[[ $status == 2 && $output == *"--session"* ]]

timeout -k 3 35 "$server" --label Build -- /usr/bin/bash --noprofile --norc -c "$program" _ local >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
[[ $(stat -c '%a:%u' "$XDG_RUNTIME_DIR/howl-sessions") == "700:$UID" ]]
[[ $(stat -c '%a:%u' "$socket") == "600:$UID" ]]
status=0
output=$("$server" -- /path/must-not-start 2>&1) || status=$?
[[ $status == 1 && $output == *"pathname already exists"* ]]
[[ $("$cli" ls) == default && $("$cli" session ls) == default ]]
[[ $("$cli" session new work) == work ]]
[[ -z $("$cli" term ls -s work) ]]
[[ $("$cli" term new -s work) == 1 ]]
local_view=$(expect_view ready -s default -t 1)
work_view=$(expect_view ready -s work -t 1)
local_pid=$(grep -m1 -Eo 'pid=[0-9]+' <<<"$local_view")
work_pid=$(grep -m1 -Eo 'pid=[0-9]+' <<<"$work_view")
[[ $local_pid != "$work_pid" ]]
[[ $local_view != *$'\033'* && $work_view != *$'\033'* ]]
[[ $("$cli" send -s work -t 1 --input $'only-work\n') == 'input queued' ]]
expect_view "$work_pid value=only-work" -s work -t 1 >/dev/null
[[ $("$cli" show -s default -t 1) != *only-work* ]]
[[ $("$cli" resize -s work -t 1 --size 30x100) == 'resize applied 30x100' ]]
"$cli" send -s work -t 1 --input $'size\n' >/dev/null
expect_view 'kernel:30 100' -s work -t 1 >/dev/null
[[ $("$cli" term new -s work) == 2 ]]
status=0
output=$("$cli" send -s default -t 2 --input $'must-not-land\n' 2>&1) || status=$?
[[ $status == 1 && $output == *"not found in the selected session"* ]]
status=0
output=$("$cli" show -s absent -t 1 2>&1) || status=$?
[[ $status == 1 && $output == *"not found in the selected session"* ]]
[[ $("$cli" term rename -s work -t 1 Review) == 1 ]]
[[ $("$cli" term ls -s work) == *'1  1 · Review'* ]]
[[ $("$cli" session rename work studio) == studio ]]
expect_view "$work_pid value=only-work" -s studio -t 1 >/dev/null
status=0
output=$("$cli" rm studio 2>&1) || status=$?
[[ $status == 1 && $output == *"still has terminals"* ]]
[[ $("$cli" term rm -s studio -t 1) == 1 ]]
[[ $("$cli" term ls -s studio) == *'2  1 · local title'* || $("$cli" term ls -s studio) == *'2  term1'* ]]
status=0
output=$("$cli" show -s studio -t 1 2>&1) || status=$?
[[ $status == 1 && $output == *"not found in the selected session"* ]]
[[ $("$cli" term new -s studio) == 3 ]]
[[ $("$cli" term rm -s studio -t 2) == 2 ]]
[[ $("$cli" term rm -s studio -t 3) == 3 ]]
[[ $("$cli" session rm studio) == studio ]]
[[ $("$cli" ls) == default && $("$cli" term ls -s default) == '  1  1 · Build' ]]
echo 'one-shot CLI: both sessions use ID 1; input, resize, label, rename and removal stay scoped'

[[ $("$cli" new history) == history ]]
[[ $("$cli" term new -s history) == 1 ]]
expect_view ready -s history -t 1 >/dev/null
[[ -z $("$cli" scrollback get -s history -t 1) ]]
"$cli" send -s history -t 1 --input $'history\n' >/dev/null
expect_view 'scroll-ready' -s history -t 1 >/dev/null
output=$("$cli" scrollback get -s history -t 1 --lines 256)
[[ $(wc -l <<<"$output") == 256 && $output != *history-001* && $output != *history-310* ]]
[[ $(grep -c '^history-[0-9][0-9][0-9]$' <<<"$output") == 256 ]]
[[ -z $("$cli" scrollback get -s default -t 1) ]]
log_tail=$("$cli" scrollback get -s history -t 1 --lines 3)
[[ "$log_tail" == "$(tail -n 3 <<<"$output")" ]]
status=0
output=$("$cli" scrollback get -s history -t 1 --lines 0 2>&1) || status=$?
[[ $status == 2 && $output == *"between 1 and 256"* ]]
"$cli" send -s history -t 1 --input $'alt\n' >/dev/null
expect_view 'alternate-ready' -s history -t 1 >/dev/null
status=0
output=$("$cli" scrollback get -s history -t 1 2>&1) || status=$?
[[ $status == 1 && $output == *"alternate screen is active"* ]]
"$cli" send -s history -t 1 --input $'primary\n' >/dev/null
expect_view 'scroll-ready' -s history -t 1 >/dev/null
[[ $("$cli" scrollback get -s history -t 1 --lines 3) == "$log_tail" ]]
"$cli" term rm -s history -t 1 >/dev/null
"$cli" rm history >/dev/null
echo 'scrollback: past rows only, ordered tail, eviction, terminal isolation and alternate-screen refusal'

timeout -k 3 15 "$server" --name beta -- /usr/bin/bash --noprofile --norc -c "$program" _ beta >"$fixture_dir/beta.log" 2>&1 &
beta=$!
wait_for_text "$fixture_dir/beta.log" '^listening unix:'
printf 'return {servers={beta="unix://%s/howl-sessions/beta.sock"}}\n' "$XDG_RUNTIME_DIR" >"$client_config"
expect_view 'beta pid=' -s beta -t 1 --server beta >/dev/null
[[ $("$cli" session ls --server beta) == beta ]]
[[ -z $("$cli" scrollback get --server beta -s beta -t 1) ]]
"$cli" send -s beta -t 1 --server beta --input $'title\n' >/dev/null
for ((attempt=0;attempt<120;attempt++)); do
    output=$("$cli" term ls --server beta -s beta)
    if [[ $output == '  1  1 · beta updated' ]]; then break; fi
    sleep .025
done
[[ $output == '  1  1 · beta updated' ]]
[[ $("$cli" stop) == 'local server: stop accepted' ]]
wait "$alpha"
alpha=
[[ ! -e $socket ]]
expect_view 'beta pid=' -s beta -t 1 --server beta >/dev/null
"$cli" send -s beta -t 1 --server beta --input $'finish\n' >/dev/null
status=0
wait "$beta" || status=$?
beta=
[[ $status == 19 ]]

printf '%s\n' 'return {listen={host="127.0.0.1",port=0}}' >"$fixture_dir/server.lua"
timeout -k 3 15 "$server" --config "$fixture_dir/server.lua" -- /usr/bin/bash --noprofile --norc -c "$program" _ routed >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening 127.0.0.1:'
read -r _ endpoint <"$fixture_dir/alpha.log"
port=${endpoint##*:}
printf 'return {servers={lab="tcp://127.0.0.1:%s"}}\n' "$port" >"$client_config"
exec {dev_fd}<>"/dev/tcp/127.0.0.1/$port"
printf 'HS\x0e\x0a' >&"$dev_fd"
status=0
IFS= read -r -N 4 -t 2 wrong_receipt <&"$dev_fd" 2>/dev/null || status=$?
[[ $status == 1 && -z $wrong_receipt ]]
exec {dev_fd}>&-
exec {dev_fd}<>"/dev/tcp/127.0.0.1/$port"
padding=$(printf '%130s' '')
printf 'HS\x0e\x11\x04\x07default%b' "${padding// /\\000}" >&"$dev_fd"
status=0
IFS= read -r -N 1 -t 2 wrong_receipt <&"$dev_fd" 2>/dev/null || status=$?
[[ $status == 1 && -z $wrong_receipt ]]
exec {dev_fd}>&-
expect_view 'routed pid=' -s default -t 1 --server lab >/dev/null
status=0
output=$("$cli" scrollback get --server lab -s default -t 1 2>&1) || status=$?
[[ $status == 1 && $output == *"account-private Unix server"* ]]
"$cli" send -s default -t 1 --server lab --input $'finish\n' >/dev/null
status=0
wait "$alpha" || status=$?
alpha=
[[ $status == 19 ]]
echo 'named Unix and TCP routes preserve scoped reads; TCP management and scrollback stay refused'


# Keep the creation failure and capacity checks independent of the old
# interactive CLI; these also exercise resource ownership after rejection.
printf '%s\n' '#!/usr/bin/bash' 'printf "child-ready\n"; IFS= read -r ignored' >"$fixture_dir/child"
chmod 700 "$fixture_dir/child"
timeout -k 3 15 "$server" -- "$PWD/$fixture_dir/child" >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
expect_view child-ready -s default -t 1 >/dev/null
printf '%s\n' '#!/howl-sessions-smoke-no-such-interpreter' >"$fixture_dir/child"
status=0
output=$("$cli" term new -s default 2>&1) || status=$?
[[ $status == 1 && $output == *"no terminal created"* ]]
[[ $("$cli" term ls -s default) == '  1  term1' ]]
expect_view child-ready -s default -t 1 >/dev/null
"$cli" stop >/dev/null
wait "$alpha"
alpha=

timeout -k 3 15 "$server" --terminals 16 -- /usr/bin/bash --noprofile --norc -c 'IFS= read -r ignored' >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
status=0
output=$("$cli" term new -s default 2>&1) || status=$?
[[ $status == 1 && $output == *"terminal limit; no terminal created"* ]]
[[ $("$cli" term ls -s default | grep -c '^  [0-9]') == 16 ]]
"$cli" stop >/dev/null
wait "$alpha"
alpha=
echo 'failed exec and live terminal capacity still refuse without mutating existing entries'


# A real PTY negotiates keyboard events and motion, then observes the Ctrl bit.
timeout -k 3 20 "$server" -- /usr/bin/python3 -u -c '
import os, re, tty
tty.setraw(0)
os.write(1, b"\x1b[>11u\x1b[?1003h\x1b[?1006hINPUT_READY\r\n")
seen = bytearray()
held_move = rb"\x1b\[<48;7;5M"
drag_order = re.compile(rb"\x1b\[<16;4;3M" + held_move +
                        rb"\x1b\[<16;7;5m\x1b\[57442;[0-9]+:3u")
while True:
    chunk = os.read(0, 256)
    if not chunk: break
    seen.extend(chunk)
    if b"\x1b[<51;4;3M" in seen:
        os.write(1, b"CTRL_MOUSE_REPORTED\r\n")
        seen.clear()
    if b"\x1b[<2;5;4M\x1b[<2;5;4m" in seen:
        os.write(1, b"RIGHT_CLICK_REPORTED\r\n")
        seen.clear()
    if drag_order.search(seen):
        os.write(1, b"DRAG_RELEASE_ORDER_VERIFIED\r\n")
        seen.clear()
' >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
expect_view INPUT_READY -s default -t 1 >/dev/null
python3 - "$cli" <<'PYTHON'
import json, subprocess, sys, time
cli = sys.argv[1]
scope = ["-s", "default", "-t", "1"]

def input_cmd(op, options=(), steps=None, rc=0):
    p = subprocess.run([cli, "input", op, *scope, *options],
                       input=None if steps is None else json.dumps(steps),
                       capture_output=True, text=True, timeout=5)
    assert p.returncode == rc, (op, p.returncode, p.stdout, p.stderr)
    return json.loads(p.stdout)

def observe(predicate):
    until = time.monotonic() + 5
    while time.monotonic() < until:
        receipt = input_cmd("status")
        if predicate(receipt):
            return receipt
        time.sleep(.01)
    raise AssertionError(receipt)

initial = input_cmd("status")
inc = str(initial["incarnation"])
assert initial["active"] is None and initial["last"] is None
assert input_cmd("run", steps=[{"op":"key_down","key":"ctrl"}], rc=1)["code"] == "invalid"
steps = [
    {"op":"key_down","key":"ctrl"},
    {"op":"wait","ms":500},
    {"op":"key_down","key":"c"},
    {"op":"key_up","key":"c"},
    {"op":"move","row":2,"col":3},
    {"op":"key_up","key":"ctrl"},
]
posted = input_cmd("run", ("--incarnation", inc), steps)
assert posted["active"]["id"] == 1
observe(lambda r: r["active"] and r["active"]["held"][0] == "ctrl")
assert input_cmd("run", steps=steps, rc=1)["code"] == "busy"
done = observe(lambda r: r["active"] is None and r["last"])
assert done["last"]["outcome"] == "completed", done
assert done["last"]["processed"] == 6 and done["last"]["written"] == 5, done
assert all(k is None for k in done["last"]["held"]), done

posted = input_cmd("run", steps=[steps[0], {"op":"wait","ms":3000}, steps[-1]])
assert posted["active"]["id"] == 2
observe(lambda r: r["active"] and r["active"]["held"][0] == "ctrl")
assert input_cmd("cancel", ("--incarnation", inc, "--id", "1"), rc=1)["code"] == "stale"
assert input_cmd("cancel", ("--incarnation", inc, "--id", "2"))["active"]["outcome"] == "cancelling"
done = observe(lambda r: r["active"] is None and r["last"]["id"] == 2)
assert done["last"]["outcome"] == "cancelled" and all(k is None for k in done["last"]["held"]), done
click = [
    {"op":"button_down","button":"right","row":3,"col":4},
    {"op":"button_up","button":"right"},
]
assert input_cmd("run", steps=click)["active"]["id"] == 3
done = observe(lambda r: r["active"] is None and r["last"]["id"] == 3)
assert done["last"]["outcome"] == "completed" and done["last"]["written"] == 2, done
assert done["last"]["held_button"] is None

drag = [
    {"op":"key_down","key":"ctrl"},
    {"op":"button_down","button":"left","row":2,"col":3},
    {"op":"move","row":4,"col":6},
    {"op":"wait","ms":3000},
    {"op":"button_up","button":"left"},
    {"op":"key_up","key":"ctrl"},
]
assert input_cmd("run", steps=drag)["active"]["id"] == 4
during = observe(lambda r: r["active"] and r["active"]["processed"] == 3)
assert during["active"]["held"][0] == "ctrl", during
assert during["active"]["held_button"] == "left", during
assert during["active"]["pointer"] == {"row":4,"col":6}, during
assert input_cmd("cancel", ("--incarnation", inc, "--id", "3"), rc=1)["code"] == "stale"
input_cmd("cancel", ("--incarnation", inc, "--id", "4"))
done = observe(lambda r: r["active"] is None and r["last"]["id"] == 4)
last = done["last"]
assert last["outcome"] == "cancelled" and last["cleanup_written"] == 2, done
assert last["held_button"] is None and all(k is None for k in last["held"]), done
print("separate CLI status survives submitter exit; stale cancellation refused; exact cancellation released Ctrl")
PYTHON
expect_view CTRL_MOUSE_REPORTED -s default -t 1 >/dev/null
expect_view RIGHT_CLICK_REPORTED -s default -t 1 >/dev/null
expect_view DRAG_RELEASE_ORDER_VERIFIED -s default -t 1 >/dev/null
"$cli" stop >/dev/null
wait "$alpha"
alpha=
echo 'real PTY verified right click and Ctrl-drag cancellation: left up before Ctrl up'


# Bare startup opens only the management socket. It stays resident even
# after every explicit session has been removed.
timeout -k 3 20 "$server" >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
[[ -z $("$cli" ls) ]]
[[ $("$cli" new work) == work ]]
[[ -z $("$cli" term ls -s work) ]]
[[ $("$cli" term new -s work) == 1 ]]
"$cli" send -s work -t 1 --input $'printf "EMPTY_SERVER_CANARY:%s\\n" "$0"\n' >/dev/null
expect_view 'EMPTY_SERVER_CANARY:/bin/sh' -s work -t 1 >/dev/null
"$cli" send -s work -t 1 --input $'exit 9\n' >/dev/null
for ((attempt=0;attempt<120;attempt++)); do
    output=$("$cli" term ls -s work)
    [[ -z $output ]] && break
    sleep .025
done
[[ -z $output && $("$cli" rm work) == work && -z $("$cli" ls) ]]
[[ -S $socket ]]
[[ $("$cli" new work) == work && $("$cli" term new -s work) == 1 ]]
"$cli" stop >/dev/null
wait "$alpha"
alpha=
[[ ! -e $socket ]]

status=0
output=$("$server" --name beta 2>&1) || status=$?
[[ $status == 2 && $output == *"empty startup requires the default local management socket"* ]]
status=0
output=$("$server" --label Bootstrap 2>&1) || status=$?
[[ $status == 2 && $output == *"--label requires a bootstrap terminal"* ]]
timeout -k 3 15 "$server" --terminals 0 -- /usr/bin/bash --noprofile --norc -c "$program" _ configured >"$fixture_dir/alpha.log" 2>&1 &
alpha=$!
wait_for_text "$fixture_dir/alpha.log" '^listening unix:'
[[ -z $("$cli" ls) ]]
[[ $("$cli" new work) == work && $("$cli" term new -s work) == 1 ]]
expect_view 'configured pid=' -s work -t 1 >/dev/null
"$cli" stop >/dev/null
wait "$alpha"
alpha=
echo 'empty startup: no bootstrap, first shell on demand, server survives an empty inventory'
