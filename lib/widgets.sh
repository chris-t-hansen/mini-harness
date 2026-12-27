# shellcheck shell=bash
# widgets.sh — the seven dialog widgets (split from ui.sh at step 11
# to honor the ~200-line budget): ui_confirm, ui_menu, ui_inputbox,
# ui_passwordbox, ui_textbox, ui_tailbox, ui_editbox.
#
# Each widget: whiptail when ui_active, a plain read/cat fallback
# otherwise, Cancel/ESC rc-isolated so set -e never fires (pitfall #21,
# fd contract in lib/ui.sh's header). Must be sourced AFTER lib/ui.sh
# (the widgets call ui_geom/ui_active/_ui_clamp).
# --- widgets ----------------------------------------------------------------

ui_confirm() { # $1 = action description; $2 = optional details file shown
             # on ESC. rc 0 = approved. Cancel — or ESC without details —
             # is a plain No; with details, ESC shows them and re-asks.
  local desc=$1 details=${2:-}
  if ui_active; then
    local rows cols h rc
    IFS=' ' read -r rows cols <<< "$(ui_geom)"
    h=$(( rows < 8 ? rows : 8 ))
    while :; do
      rc=0
      whiptail --title 'Approval required' --defaultno \
               --yesno "$desc" "$h" "$cols" 1>&2 || rc=$?
      case $rc in
        0) return 0 ;;
        1) return 1 ;;
        255)
          if [[ -n $details && -f $details ]]; then
            whiptail --title 'Details (ESC goes back)' --scrolltext \
                     --textbox "$details" "$rows" "$cols" 1>&2 || true
            continue
          fi
          return 1
          ;;
      esac
    done
  fi
  local a
  read -rp "approve $desc? [y/N] " a || a=n
  [[ $a == [yY] ]]
}

ui_menu() { # $1 = title; rest = tag/desc pairs. Prints the chosen tag;
          # rc 1 = cancelled (set -e-safe: callers use `if tag=$(ui_menu ...)`).
  local title=$1; shift
  local -a items=("$@")
  if (( ${#items[@]} == 0 || ${#items[@]} % 2 )); then
    log 'ui_menu needs tag/desc pairs'
    return 1
  fi
  if ui_active; then
    local rows cols lh out rc=0
    IFS=' ' read -r rows cols <<< "$(ui_geom)"
    lh=$(( rows > 9 ? rows - 8 : 1 ))
    out=$(whiptail --title "$title" --menu "$title" "$rows" "$cols" "$lh" \
                    "${items[@]}" 3>&1 1>&2 2>&3) || rc=$?
    if (( rc != 0 )); then return 1; fi
    printf '%s' "$out"
    return 0
  fi
  # plain: numbered list; the answer may be a number or the tag itself
  local i pick
  printf '%s\n' "$title" >&2
  for i in "${!items[@]}"; do
    if (( i % 2 == 0 )); then
      printf '  %d) %-16s %s\n' $(( i / 2 + 1 )) "${items[$i]}" "${items[$(( i + 1 ))]}" >&2
    fi
  done
  read -rp 'choose (number or name, blank = cancel): ' pick || return 1
  if [[ -z $pick ]]; then return 1; fi
  if [[ $pick =~ ^[0-9]+$ ]] && (( pick >= 1 && pick * 2 <= ${#items[@]} )); then
    printf '%s' "${items[$(( (pick - 1) * 2 ))]}"
    return 0
  fi
  for i in "${!items[@]}"; do
    if (( i % 2 == 0 )) && [[ ${items[$i]} == "$pick" ]]; then
      printf '%s' "$pick"
      return 0
    fi
  done
  log "no such choice: $pick"
  return 1
}

ui_inputbox() { # $1 = prompt, $2 = optional default; prints the text,
              # rc 1 = cancelled. Empty input is a valid (rc 0) answer.
  if ui_active; then
    local cols out rc=0
    IFS=' ' read -r _ cols <<< "$(ui_geom)"
    out=$(whiptail --title "$1" --inputbox "$1" 8 "$cols" "${2:-}" \
                    3>&1 1>&2 2>&3) || rc=$?
    if (( rc != 0 )); then return 1; fi
    printf '%s' "$out"
    return 0
  fi
  local v
  read -rp "$1${2:+ [$2]}: " v || return 1
  printf '%s' "$v"
}

ui_passwordbox() { # $1 = prompt; prints the secret, rc 1 = cancelled.
                 # The value is never echoed, logged, or stored by this
                 # layer — what the caller does with it is its business.
  if ui_active; then
    local cols out rc=0
    IFS=' ' read -r _ cols <<< "$(ui_geom)"
    out=$(whiptail --title "$1" --passwordbox "$1" 8 "$cols" \
                    3>&1 1>&2 2>&3) || rc=$?
    if (( rc != 0 )); then return 1; fi
    printf '%s' "$out"
    return 0
  fi
  local v
  read -rsp "$1: " v || return 1
  printf '\n' >&2
  printf '%s' "$v"
}

ui_textbox() { # $1 = file, $2 = optional title. No output, no cancel
             # semantics: it is a "press OK when done reading" box.
  if ui_active; then
    local rows cols
    IFS=' ' read -r rows cols <<< "$(ui_geom)"
    whiptail --title "${2:-$1}" --scrolltext \
             --textbox "$1" "$rows" "$cols" 1>&2 || true
  else
    if [[ -n ${2:-} ]]; then printf -- '--- %s ---\n' "$2" >&2; fi
    cat -- "$1" >&2
  fi
}

ui_tailbox() { # $1 = file, $2 = optional title. Live tail view; plain
             # mode shows the last lines (what a person usually wants
             # from a transcript anyway).
  if ui_active; then
    local rows cols
    IFS=' ' read -r rows cols <<< "$(ui_geom)"
    whiptail --title "${2:-$1}" --tailbox "$1" "$rows" "$cols" 1>&2 || true
  else
    tail -n "${TAILBOX_LINES:-40}" -- "$1" >&2
  fi
}

ui_editbox() { # $1 = file; prints the edited content, rc 1 = cancelled.
             # NOTE on real whiptail: --editbox is line-oriented; long
             # multi-line texts are clunky there. Plain mode uses
             # $EDITOR, which is the better tool — pick UI_MODE=plain
             # (or just edit SYSTEM_PROMPT_FILE directly) for real work.
  if ui_active; then
    local rows cols out rc=0
    IFS=' ' read -r rows cols <<< "$(ui_geom)"
    out=$(whiptail --title "${1##*/}" --editbox "$1" "$rows" "$cols" \
                    3>&1 1>&2 2>&3) || rc=$?
    if (( rc != 0 )); then return 1; fi
    printf '%s' "$out"
    return 0
  fi
  # plain: $EDITOR needs a real tty on stdin (we are inside a $(), so
  # stdout is already a pipe — the editor gets /dev/tty for both)
  if [[ ! -t 0 ]]; then
    log 'ui_editbox: editing needs a terminal; printing the text instead'
    cat -- "$1"
    return 1
  fi
  local ed=${EDITOR:-vi}
  if ! command -v "$ed" > /dev/null 2>&1; then
    log "ui_editbox: no editor ($ed) — showing the file instead of editing"
    cat -- "$1"
    return 1
  fi
  if "$ed" "$1" < /dev/tty > /dev/tty 2>&1; then
    cat -- "$1"
  else
    return 1
  fi
}
