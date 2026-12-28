# shellcheck shell=bash
# ui.sh — the modal layer (build step 10): whiptail dialogs for the
# discrete decisions (approvals, pickers, secret entry, file review),
# plain read/cat fallbacks for everything else. The chat surface itself
# is NEVER a dialog: replies, thinking, and tool output stay plain ANSI.
#
# UI_MODE (env or .env; read at call time, never captured at source
# time — load_env runs after the libs are sourced):
#   auto     default: dialogs only when stdin AND stdout are ttys,
#            TERM != dumb, and whiptail exists
#   plain    never dialogs (pipes, CI, tests)
#   whiptail always dialogs. Real whiptail needs a terminal; this mode
#            exists so tests can drive the dialog paths with the
#            scripts/fake_whiptail double. Forcing it over a pipe with
#            real whiptail is the user's own funeral.
#
# whiptail's fd contract (why every call looks contorted):
#   the box is drawn on STDOUT, the user's answer is printed on STDERR,
#   Cancel exits 1, ESC exits 255. To capture the answer without eating
#   the box, the classic dance 3>&1 1>&2 2>&3 swaps them: fd1 -> the
#   real stderr (box visible even inside a $()), fd2 -> the capture.
#   Widgets with no answer (yesno/msgbox/textbox) are called directly
#   with 1>&2 instead. And because Cancel/ESC are non-zero exits, every
#   call is rc-isolated (`|| rc=$?`) or runs inside `if` — set -e must
#   never treat "the user pressed Escape" as a crash (pitfall #21).

# --- mode + geometry -------------------------------------------------------

ui_active() { # rc 0 when dialogs should be used
  case ${UI_MODE:-auto} in
    whiptail) command -v whiptail > /dev/null 2>&1 ;;
    plain)    return 1 ;;
    auto)
      if [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] &&
         command -v whiptail > /dev/null 2>&1; then
        return 0
      fi
      return 1
      ;;
    *) log "unknown UI_MODE '${UI_MODE}' (auto|plain|whiptail); using plain"; return 1 ;;
  esac
}

ui_interactive() { # rc 0 when the harness may ask the human something:
                 # a tty on stdin, or dialogs forced on (the test seam).
                 # This is what keeps piped runs secure: no tty + no
                 # forced dialogs = the approval gate denies.
  if [[ ${UI_MODE:-auto} == whiptail ]]; then return 0; fi
  [[ -t 0 ]]
}

_ui_clamp() { # $1 rows $2 cols; dialog geometry, capped 30x100 (AGENTS.md)
  local r=$1 c=$2
  r=$(( r > 30 ? 30 : r ));  r=$(( r < 6 ? 6 : r ))
  c=$(( c > 100 ? 100 : c )); c=$(( c < 40 ? 40 : c ))
  printf '%s %s' "$r" "$c"
}

ui_geom() { # prints "ROWS COLS" from the controlling terminal
  local rows=24 cols=80 sz
  sz=$(stty size 2> /dev/null < /dev/tty || true)
  if [[ $sz =~ ^[0-9]+[[:space:]]+[0-9]+$ ]]; then
    IFS=' ' read -r rows cols <<< "$sz"
  fi
  _ui_clamp "$rows" "$cols"
}

ui_status_line() { # single source of truth for the REPL status line
  local t_seg=''
  if [[ -n ${THINKING:-} ]]; then t_seg=" | thinking $THINKING"; fi
  printf 'session %s | profile %s | model %s%s | workspace %s  (type /help)' \
    "$SID" "$PROFILE" "$MODEL" "$t_seg" "$WORKSPACE"
}

ui_term_cols() { # prints the terminal width: tty size, numeric $COLUMNS, else 80.
                 # Deliberately NOT ui_geom: that clamps to 40-100 for dialogs.
  local cols=80 sz=''
  if [[ -t 2 ]]; then
    sz=$(stty size 2> /dev/null < /dev/tty || true)  # failure must not abort (set -e)
  fi
  if [[ $sz =~ ^[0-9]+[[:space:]]+([0-9]+)$ ]]; then
    cols=${BASH_REMATCH[1]}
  elif [[ ${COLUMNS:-} =~ ^[0-9]+$ ]]; then
    cols=$COLUMNS
  fi
  (( 10#$cols >= 1 )) || cols=80
  printf '%s' "$(( 10#$cols ))"
}

ui_rule() { # one line of '-' as wide as the terminal (no loop)
  local s
  printf -v s '%*s' "$(ui_term_cols)" ''
  printf '%s' "${s// /-}"
}

ui_prompt_status() { # per-prompt dim rule/status/rule block above '> ' (interactive tty only)
  local show=0
  if [[ ${PROMPT_STATUS:-auto} == 1 ]]; then
    show=1
  elif [[ ${PROMPT_STATUS:-auto} == auto && -t 0 && -t 2 && ${TERM:-dumb} != dumb ]]; then
    show=1
  fi
  (( show )) || return 0
  local c_dim='' c_reset=''
  if [[ -t 2 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    c_dim=$'\033[2m'
    c_reset=$'\033[0m'
  fi
  local rule
  rule=$(ui_rule)
  printf '%s%s%s\n%s%s%s\n%s%s%s\n' \
    "$c_dim" "$rule" "$c_reset" \
    "$c_dim" "$(ui_status_line)" "$c_reset" \
    "$c_dim" "$rule" "$c_reset" >&2
}

ui_banner() { # startup title for the interactive REPL (stderr)
  local mode=${BANNER:-auto} show=1
  case $mode in
    0|never|off) show=0 ;;
    auto)
      if [[ ! -t 2 || ${TERM:-dumb} == dumb ]]; then show=0; fi ;;
    1|always|on) ;;
    *)
      log "unknown BANNER '${mode}' (auto|1|0); using auto"
      if [[ ! -t 2 || ${TERM:-dumb} == dumb ]]; then show=0; fi ;;
  esac

  if (( show )); then
    local rows=24 cols=${COLUMNS:-80} sz
    if [[ -t 2 ]]; then
      sz=$(stty size 2> /dev/null < /dev/tty || true)
      if [[ $sz =~ ^[0-9]+[[:space:]]+[0-9]+$ ]]; then
        IFS=' ' read -r rows cols <<< "$sz"
      fi
    fi
    if (( cols >= 60 )); then
      local ver="v${VERSION:-0.1.0}"
      local pad_m='' pad_h='' pad_v='' w=$(( cols > 80 ? 80 : cols ))
      printf -v pad_m '%*s' $(( (w - 27) / 2 )) ''
      printf -v pad_h '%*s' $(( (w - 58) / 2 )) ''
      printf -v pad_v '%*s' $(( (w - ${#ver}) / 2 )) ''

      local c_logo='' c_dim='' c_reset=''
      if [[ -t 2 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
        c_logo=$'\033[1;32m'
        c_dim=$'\033[2m'
        c_reset=$'\033[0m'
      fi

      {
        printf '\n'
        printf '%s%s███╗   ███╗██╗███╗   ██╗██╗%s\n' "$c_logo" "$pad_m" "$c_reset"
        printf '%s%s████╗ ████║██║████╗  ██║██║%s\n' "$c_logo" "$pad_m" "$c_reset"
        printf '%s%s██╔████╔██║██║██╔██╗ ██║██║%s\n' "$c_logo" "$pad_m" "$c_reset"
        printf '%s%s██║╚██╔╝██║██║██║╚██╗██║██║%s\n' "$c_logo" "$pad_m" "$c_reset"
        printf '%s%s██║ ╚═╝ ██║██║██║ ╚████║██║%s\n' "$c_logo" "$pad_m" "$c_reset"
        printf '%s%s╚═╝     ╚═╝╚═╝╚═╝  ╚═══╝╚═╝%s\n' "$c_logo" "$pad_m" "$c_reset"
        printf '%s%s██╗  ██╗ █████╗ ██████╗ ███╗   ██╗███████╗███████╗███████╗%s\n' "$c_logo" "$pad_h" "$c_reset"
        printf '%s%s██║  ██║██╔══██╗██╔══██╗████╗  ██║██╔════╝██╔════╝██╔════╝%s\n' "$c_logo" "$pad_h" "$c_reset"
        printf '%s%s███████║███████║██████╔╝██╔██╗ ██║█████╗  ███████╗███████╗%s\n' "$c_logo" "$pad_h" "$c_reset"
        printf '%s%s██╔══██║██╔══██║██╔══██╗██║╚██╗██║██╔══╝  ╚════██║╚════██║%s\n' "$c_logo" "$pad_h" "$c_reset"
        printf '%s%s██║  ██║██║  ██║██║  ██║██║ ╚████║███████╗███████║███████║%s\n' "$c_logo" "$pad_h" "$c_reset"
        printf '%s%s╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝╚══════╝╚══════╝╚══════╝%s\n' "$c_logo" "$pad_h" "$c_reset"
        printf '%s%s%s%s\n' "$c_dim" "$pad_v" "$ver" "$c_reset"
        printf '\n'
      } >&2
    fi
  fi

  # on an interactive tty, ui_prompt_status prints the status line right
  # above '> ' on every turn; only emit it here when piped / non-tty
  if [[ ! -t 0 || ! -t 2 || ${TERM:-dumb} == dumb ]]; then
    printf '%s\n' "$(ui_status_line)" >&2
  fi
}
# The widget functions (ui_confirm ... ui_editbox) live in
# lib/widgets.sh, sourced right after this file.
