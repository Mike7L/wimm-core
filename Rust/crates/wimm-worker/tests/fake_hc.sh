#!/bin/sh
# Stands in for `hc` and the adapter on the other computer: no network. A test
# copies this file into a folder of its own; the state is files beside it.
#   routes.json            what `cli.mjs routes` prints
#   events/<run id>.json   what `cli.mjs receipt <run id>` prints (else [])
#   terminals/<run id>     "live" or "finished <code>"; `run` writes it
#   dies                   present: a started terminal is finished with code 1
#   screen                 what `read` prints
#   failure                present: every call fails with this message
#   calls                  one line per call
#   files/                 what `file write` received
set -eu
PATH=/usr/bin:/bin
dir=$(cd "$(dirname "$0")" && pwd)
printf '%s\n' "$*" >> "$dir/calls"
refuse() {
  printf '{"error":{"kind":"unavailable","message":"%s"}}\n' "$1"
  exit 1
}
if [ -f "$dir/failure" ]; then refuse "$(cat "$dir/failure")"; fi
label=
for word in "$@"; do
  case "$word" in wimm.run=*) label=${word#wimm.run=} ;; esac
done
# What a program wrote, as `hc exec --json` reports it.
printed() {
  printf '{"code":0,"stdout":"%s","stderr":"","timed_out":false}\n' "$(base64 | tr -d '\n')"
}
failed() {
  printf '{"code":1,"stdout":"","stderr":"%s","timed_out":false}\n' "$(printf '%s' "$1" | base64 | tr -d '\n')"
  exit 0
}
command=$1
shift
case "$command" in
  read | ls) ;;
  *) case " $* " in *" --on box "*) ;; *) refuse "no such machine" ;; esac ;;
esac
case "$command" in
  exec)
    cwd=
    while [ "$1" != "--" ]; do
      if [ "$1" = "--cwd" ]; then
        cwd=$2
        shift
      fi
      shift
    done
    shift
    if [ "$1 $2" = "node -p" ]; then
      printf 'C:\\Users\\Test\r\n' | printed
      exit 0
    fi
    [ "$cwd" = 'C:\Users\Test\adapter' ] || failed "wrong folder: $cwd"
    case "$3" in
      routes)
        [ "$4 $5" = "--exchange exchange" ] || failed "no exchange"
        printed < "$dir/routes.json"
        ;;
      receipt)
        [ "$5 $6" = "--exchange exchange" ] || failed "no exchange"
        if [ -f "$dir/events/$4.json" ]; then
          printed < "$dir/events/$4.json"
        else
          printf '[]' | printed
        fi
        ;;
      *) failed "unknown adapter command" ;;
    esac
    ;;
  file)
    for word in "$@"; do path=$word; done
    mkdir -p "$dir/files/$(dirname "$path")"
    cat > "$dir/files/$path"
    printf '{"bytes":%s}\n' "$(wc -c < "$dir/files/$path" | tr -d ' ')"
    ;;
  run)
    mkdir -p "$dir/terminals"
    if [ -f "$dir/dies" ]; then
      echo "finished 1" > "$dir/terminals/$label"
    else
      echo live > "$dir/terminals/$label"
    fi
    printf '{"address":"box/t1","state":"live"}\n'
    ;;
  ls)
    if [ -f "$dir/terminals/$label" ]; then
      read -r state code < "$dir/terminals/$label" || true
      printf '{"terminals":[{"address":"box/t1","state":"%s","exit_code":%s}]}\n' "$state" "${code:-null}"
    else
      printf '{"terminals":[]}\n'
    fi
    ;;
  read)
    if [ -f "$dir/screen" ]; then cat "$dir/screen"; fi
    ;;
  *) exit 2 ;;
esac
