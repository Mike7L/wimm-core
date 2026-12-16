#!/bin/bash
# Manual transport only. No shell command from a packet, no automatic model call.
set -euo pipefail
remote=Projects/wimm-execution-v1-test-1215
opts=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10)
folder="${2:?usage: sofia.sh routes|send|receive|status|simulate|publish|run DIRECTORY [RUN_ID] [PROJECT ENVIRONMENT]}"
[[ -d "$folder" && "$folder" == /* ]] || { echo "Use an absolute exchange directory" >&2; exit 2; }
id="${3:-}"
if [[ "$1" != routes && "$1" != publish ]]; then
    [[ "$id" =~ ^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$ ]] || exit 2
fi
receive() {
    local tmp
    tmp=$(mktemp "$folder/.receipt.XXXXXX")
    scp "${opts[@]}" "sofia-01:$remote/exchange/$id.events.json" "$tmp"
    mv "$tmp" "$folder/$id.events.json"
}
send() {
    [[ -f "$folder/$id.request.json" && ! -L "$folder/$id.request.json" ]] || exit 2
    scp "${opts[@]}" "$folder/$id.request.json" "sofia-01:$remote/exchange/$id.request.json"
}
# Only operator-selected directory names go into SSH arguments. Neither
# executable names nor paths are read from the incoming request.
session() {
    local project=$1 environment=$2 action=$3
    shift 3
    [[ "$project" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ && "$environment" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || exit 2
    ssh "${opts[@]}" sofia-01 "cd $remote && powershell -NoProfile -File .\windows-session.ps1 -Action $action -Project $project -EnvironmentName $environment -Tests $*"
}
case "$1" in
    publish)
        session "$3" "$4" publish
        scp "${opts[@]}" "sofia-01:$remote/exchange/*.route.json" "$folder/" ;;
    run)
        [[ "${WIMM_PRIVATE_MODE:-0}" == 0 && -z "${WIMM_TEST_MODE:-}" ]] || exit 2
        [[ "$(defaults read group.com.wimm.app privateMode)" == 0 ]] || exit 2
        packet="$folder/$id.request.json"
        [[ -f "$packet" && ! -L "$packet" ]] || exit 2
        digest=$(shasum -a 256 < "$packet" | cut -d' ' -f1)
        node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1])),null,2))' "$packet"
        echo 'Approve a real Codex run by entering runID:'
        read -r approval
        [[ "$approval" == "$id" && "$(defaults read group.com.wimm.app privateMode)" == 0 ]] || exit 2
        send
        session "$4" "$5" run -RunID "$id" -Approval "$digest"
        receive ;;

    routes) scp "${opts[@]}" "sofia-01:$remote/exchange/*.route.json" "$folder/" ;;
    send) send ;;
    receive) receive ;;
    status)
        ssh "${opts[@]}" sofia-01 "cd $remote && node cli.mjs status $id --exchange exchange"
        receive ;;
    simulate)
        node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1])); if(!["Synthetic runner","Synthetic analyst"].includes(r.route.executor))process.exit(1)' "$folder/$id.request.json"
        send
        ssh "${opts[@]}" sofia-01 "cd $remote && node simulate.mjs exchange $id"
        receive ;;
    *) exit 2 ;;
esac
