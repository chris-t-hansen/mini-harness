# shellcheck shell=bash
# spinner.sh — network-wait feedback + background curl runner (build step 9).
#
# curl_spin <label> <curl args...>: runs curl with stdout/stderr captured
# to files (CURL_OUT / CURL_ERR globals), spins on a tty stderr while it
# runs, and returns curl's exit code. Also sets CURL_MS (wall time).
# Non-interactive runs (piped one-shot, tests) skip the spinner entirely
# and stay byte-identical to the old silent path.
#
# AGENTS.md rule: the spinner is a kill -0 polling loop — NEVER a whiptail
# --gauge for network waits. The rc-file guard is the zombie fix: kill -0
# keeps returning success after the child exits (it only fails for unknown
# pids), so kill -0 alone would poll forever (bash-pitfalls #18).

SPINNER=${SPINNER:-1}
SPINNER_FRAMES=('|' '/' '-' '\')

spin_draw() { # $1 = frame counter, $2 = label; one \r-refreshed line on stderr
  printf '\r%s %s' "${SPINNER_FRAMES[$(( $1 % ${#SPINNER_FRAMES[@]} ))]}" "$2" >&2
}

spin_erase() { # blank the spinner line so real output starts at column 0
  printf '\r%*s\r' "${COLUMNS:-80}" '' >&2
}

curl_spin() { # $1 = label, rest = curl args including the URL; rc = curl's
           # exit code. Sets CURL_OUT, CURL_ERR, CURL_MS.
  local label=$1; shift
  local out err rcfile pid rc=0 i=0 t0
  out=$(mktemp); err=$(mktemp); rcfile=$(mktemp)
  CURL_OUT=$out; CURL_ERR=$err
  t0=$(date +%s%3N)
  if [[ ${SPINNER:-1} == 1 && -t 2 ]]; then
    # the wrapper writes curl's rc to a file: $? cannot be smuggled out of
    # a background job any other way (and `cmd; $?` after a later command
    # is worthless — bash-pitfalls #20)
    ( curl "$@" > "$out" 2> "$err"; printf '%s' "$?" > "$rcfile" ) &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      if [[ -s $rcfile ]]; then break; fi   # zombie guard (header comment)
      spin_draw "$i" "$label"
      i=$(( i + 1 ))
      sleep 0.1
    done
    wait "$pid" 2>/dev/null || true
    spin_erase
    rc=$(cat "$rcfile"); rc=${rc:-0}
  else
    # rc captured FIRST: `curl ... || true` would erase it (pitfall #20)
    curl "$@" > "$out" 2> "$err" || rc=$?
  fi
  rm -f "$rcfile"
  CURL_MS=$(( $(date +%s%3N) - t0 ))
  return "$rc"
}
