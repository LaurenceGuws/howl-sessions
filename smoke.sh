#!/usr/bin/bash
# Exercise the standalone artifacts over an ephemeral, synthetic loopback session.
set -euo pipefail

server=$1 host=$2 config=$3
coproc fixture {
    exec timeout -k 3 15 "$server" --config "$config" -- /usr/bin/bash --noprofile --norc -c \
        'IFS= read -r word; [[ $word == done ]] && exit 7; exit 9'
}
pid=$fixture_PID
trap 'if [[ -n $pid ]]; then kill -TERM "$pid" 2>/dev/null || :; wait "$pid" || :; fi' EXIT
read -r -t 5 listening endpoint <&"${fixture[0]}"
[[ $listening == listening && $endpoint == 127.0.0.1:* ]]
port=${endpoint##*:}
output=$(timeout 5 "$host" attach 127.0.0.1 "$port" --input $'done\n')
[[ $output == *"input queued"* ]]
status=0
wait "$pid" || status=$?
pid=
[[ $status == 7 ]]
