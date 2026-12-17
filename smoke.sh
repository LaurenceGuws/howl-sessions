#!/usr/bin/bash
# Exercise the exact standalone artifacts through one owner-private socket.
set -euo pipefail

server=$1 cli=$2
mkdir -p .zig-cache
fixture_dir=$(mktemp -d .zig-cache/session-smoke.XXXXXXXX)
pid=
cleanup() {
    if [[ -n $pid ]]; then
        kill -TERM "$pid" 2>/dev/null || :
        wait "$pid" || :
    fi
    rm -f -- "$fixture_dir/private/session.sock" "$fixture_dir/config.lua"
    rmdir -- "$fixture_dir/private" "$fixture_dir"
}
trap cleanup EXIT
mkdir -m 700 "$fixture_dir/private"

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
output=$(timeout 5 "$cli" attach socket "$socket" --input $'done\n')
[[ $output == *"input queued"* ]]
status=0
wait "$pid" || status=$?
pid=
[[ $status == 7 && ! -e $socket ]]
