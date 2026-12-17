#!/usr/bin/bash
# Exercise the exact artifacts through an owner-private socket and an owned route.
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
    rm -f -- "$fixture_dir/private/session.sock" "$fixture_dir/config.lua" "$fixture_dir/routes.lua"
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

printf '%s\n' 'return {listen={host="127.0.0.1",port=0}}' > "$fixture_dir/config.lua"
coproc routed_fixture {
    exec timeout -k 3 15 "$server" --config "$fixture_dir/config.lua" -- \
        /usr/bin/bash --noprofile --norc -c 'IFS= read -r word; [[ $word == routed ]] && exit 8; exit 9'
}
pid=$routed_fixture_PID
read -r -t 5 listening endpoint <&"${routed_fixture[0]}"
[[ $listening == listening && $endpoint == 127.0.0.1:* ]]
port="${endpoint##*:}"
printf 'return { transports={loop={kind="direct"}}, routes={["lab/session"]={transport="loop",destination_host="127.0.0.1",destination_port=%s}} }\n' "$port" > "$fixture_dir/routes.lua"

status=0
output=$(timeout 5 "$cli" attach route lab/unknown --config "$fixture_dir/routes.lua" 2>&1) || status=$?
[[ $status == 1 && $output == *"Hopward does not know that route"* ]]
output=$(timeout 5 "$cli" attach route lab/session --config "$fixture_dir/routes.lua" --input $'routed\n')
[[ $output == *"input queued"* ]]
status=0
wait "$pid" || status=$?
pid=
[[ $status == 8 ]]
