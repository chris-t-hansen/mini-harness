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
# The widget functions (ui_confirm ... ui_editbox) live in
# lib/widgets.sh, sourced right after this file.
