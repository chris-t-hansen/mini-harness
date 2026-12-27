# shellcheck shell=bash
# tags.sh — @file and @file:start-end tagging for user messages.
#
# Expands @path tokens in user prompts into [attached file: ...] blocks
# before the turn is logged to SQLite, so REPL, one-shot, --resume, and
# --replay all share one path. Tuned for small (~2B) models:
#   - supports @file:start-end (and @file:line) slices to save context
#   - caps total attached bytes against CONTEXT_LIMIT (not just MAX_BYTES)
#   - reuses jail() and the binary NUL-byte guard from tools.sh/files.sh
#
# Must be sourced AFTER lib/tools.sh (calls jail()).

_tag_is_binary() { # $1 = resolved file path; rc 0 if NUL byte in first 4 KiB
  local hexdump
  hexdump=$(head -c 4096 -- "$1" | od -An -v -tx1)
  [[ $hexdump == *' 00'* ]]
}

_tag_extract_tokens() { # $1 = text; prints raw @-prefixed tokens (without @), one per line
  # Only tokens starting with @ (optionally after opening bracket/quote) match,
  # so email addresses like user@example.com are never touched.
  awk '{
    for (i = 1; i <= NF; i++) {
      t = $i
      sub(/^[\(\[\047"]+/, "", t)
      if (substr(t, 1, 1) == "@" && length(t) > 1) {
        print substr(t, 2)
      }
    }
  }' <<<"$1"
}

_tag_split_range() { # $1 = token (without @); sets TAG_PATH, TAG_START, TAG_END
  local tok=$1
  TAG_PATH=$tok
  TAG_START=''
  TAG_END=''
  # If the literal path exists in WORKSPACE, do not treat a trailing :N as a range.
  local probe
  if probe=$(jail "$tok" 2>/dev/null) && [[ -f $probe ]]; then
    return 0
  fi
  if [[ $tok =~ ^(.+):([0-9]+)-([0-9]+)$ ]]; then
    TAG_PATH=${BASH_REMATCH[1]}
    TAG_START=${BASH_REMATCH[2]}
    TAG_END=${BASH_REMATCH[3]}
  elif [[ $tok =~ ^(.+):([0-9]+)$ ]]; then
    TAG_PATH=${BASH_REMATCH[1]}
    TAG_START=${BASH_REMATCH[2]}
    TAG_END=${BASH_REMATCH[2]}
  fi
}

expand_file_tags() { # $1 = user text; prints text + any [attached file: ...] blocks
  local text=$1
  # Fast path: no '@' anywhere in the message
  if [[ $text != *@* ]]; then
    printf '%s' "$text"
    return 0
  fi

  local limit=${CONTEXT_LIMIT:-32768}
  local maxb=${MAX_BYTES:-48000}
  local budget=${TAG_MAX_BYTES:-$(( limit * 3 / 2 ))}
  if (( budget > maxb )); then budget=$maxb; fi
  if (( budget < 0 )); then budget=0; fi
  local remaining=$budget

  local -a tokens=()
  mapfile -t tokens < <(_tag_extract_tokens "$text")
  if (( ${#tokens[@]} == 0 )); then
    printf '%s' "$text"
    return 0
  fi

  local -A seen=()
  local attachments='' tok stripped p out key nbytes nlines body header
  for tok in "${tokens[@]}"; do
    # Try raw token first; if it doesn't resolve to an existing file,
    # strip trailing prose punctuation like "edit @README.md." or "(@a.txt, @b.txt)".
    _tag_split_range "$tok"
    if ! out=$(jail "$TAG_PATH") || [[ ! -e $out ]]; then
      stripped=$tok
      while [[ -n $stripped ]]; do
        case ${stripped: -1} in
          .|,|';'|:|'!'|'?'|')'|']'|"'"|'"') stripped=${stripped%?} ;;
          *) break ;;
        esac
      done
      if [[ -n $stripped && $stripped != "$tok" ]]; then
        _tag_split_range "$stripped"
      fi
    fi

    if ! out=$(jail "$TAG_PATH"); then
      log "tag skipped: $out"
      continue
    fi
    p=$out

    if [[ -d $p ]]; then
      log "tag skipped: $TAG_PATH is a directory"
      continue
    fi
    if [[ ! -f $p ]]; then
      # Only warn if it looks like a file path (has / or .); bare words like
      # @TODO or @alice stay silent so ordinary prose is not noisy.
      if [[ $TAG_PATH == */* || $TAG_PATH == *.* ]]; then
        log "tag skipped: no such file: $TAG_PATH"
      fi
      continue
    fi

    if [[ -n $TAG_START ]]; then
      if (( TAG_START < 1 || TAG_END < TAG_START )); then
        log "tag skipped: invalid line range $TAG_START-$TAG_END for $TAG_PATH"
        continue
      fi
    fi

    key="$p:${TAG_START:-all}-${TAG_END:-all}"
    if [[ -n ${seen[$key]:-} ]]; then continue; fi
    seen[$key]=1

    if _tag_is_binary "$p"; then
      log "tag skipped: $TAG_PATH looks binary"
      continue
    fi

    if (( remaining <= 0 )); then
      log "tag skipped: $TAG_PATH (context budget of $budget bytes exhausted)"
      continue
    fi

    nbytes=$(wc -c < "$p")
    nlines=$(awk 'END{print NR}' < "$p")
    if [[ -n $TAG_START ]]; then
      body=$(awk -v s="$TAG_START" -v e="$TAG_END" \
        'NR>=s && NR<=e {printf "%5d  %s\n", NR, $0}' < "$p")
      if [[ $TAG_START == "$TAG_END" ]]; then
        header="[attached file: $TAG_PATH line $TAG_START of $nlines]"
      else
        header="[attached file: $TAG_PATH lines $TAG_START-$TAG_END of $nlines]"
      fi
    else
      body=$(awk '{printf "%5d  %s\n", NR, $0}' < "$p")
      header="[attached file: $TAG_PATH ($nbytes bytes, $nlines lines)]"
    fi

    if (( ${#body} > remaining )); then
      body=${body:0:remaining}
      body+=$'\n'"[... truncated at ${remaining} bytes (context budget); use @${TAG_PATH}:START-END for a specific slice ...]"
      remaining=0
    else
      remaining=$(( remaining - ${#body} ))
    fi

    if [[ -n $attachments ]]; then attachments+=$'\n\n'; fi
    attachments+="$header"$'\n'"$body"
    log "attached: $header"
  done

  if [[ -z $attachments ]]; then
    printf '%s' "$text"
  else
    printf '%s\n\n%s' "$text" "$attachments"
  fi
}
