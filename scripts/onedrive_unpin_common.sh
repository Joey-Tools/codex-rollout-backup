#!/bin/bash

onedrive_cli() {
  if [ -n "${ONEDRIVE_CLI_PATH:-}" ]; then
    if [ -x "$ONEDRIVE_CLI_PATH" ]; then
      printf '%s\n' "$ONEDRIVE_CLI_PATH"
      return 0
    fi

    return 1
  fi

  if [ -x /Applications/OneDrive.App/Contents/MacOS/OneDrive ]; then
    printf '%s\n' /Applications/OneDrive.App/Contents/MacOS/OneDrive
  elif [ -x /Applications/OneDrive.app/Contents/MacOS/OneDrive ]; then
    printf '%s\n' /Applications/OneDrive.app/Contents/MacOS/OneDrive
  else
    return 1
  fi
}

fileprovider_evict_cmd() {
  if [ -n "${FILEPROVIDER_EVICT_CMD:-}" ]; then
    if [ -x "$FILEPROVIDER_EVICT_CMD" ]; then
      printf '%s\n' "$FILEPROVIDER_EVICT_CMD"
      return 0
    fi

    return 1
  fi

  if [ -x /usr/bin/osascript ]; then
    printf '%s\n' /usr/bin/osascript
    return 0
  fi

  return 1
}

path_is_dataless() {
  local path="$1"
  local flags

  flags=$(/usr/bin/stat -f%Sf "$path" 2>/dev/null || true)
  printf '%s' "$flags" | grep -Fq 'dataless'
}

supports_onedrive_unpin() {
  local root_link="${ONEDRIVE_ROOT:-$HOME/OneDrive}"
  local resolved_root

  [ -L "$root_link" ] || return 1
  resolved_root=$(cd "$root_link" && pwd -P) || return 1

  case "$resolved_root" in
    "$HOME/Library/CloudStorage/"*) ;;
    *) return 1 ;;
  esac

  onedrive_cli >/dev/null || fileprovider_evict_cmd >/dev/null
}

resolve_existing_path() {
  local path="$1"
  local dir

  dir=$(cd "$(dirname "$path")" && pwd -P) || return 1
  printf '%s/%s\n' "$dir" "$(basename "$path")"
}

onedrive_getpin_output() {
  local path="$1"
  local cli
  local resolved_path

  cli=$(onedrive_cli) || return 1
  resolved_path=$(resolve_existing_path "$path") || return 1

  "$cli" /getpin "$resolved_path" 2>&1 || true
}

wait_for_onedrive_ready() {
  local path="$1"
  local attempts="${2:-${ONEDRIVE_UNPIN_READY_ATTEMPTS:-10}}"
  local delay_seconds="${3:-${ONEDRIVE_UNPIN_READY_DELAY_SECONDS:-1}}"
  local attempt=1
  local output=""
  local resolved_path

  resolved_path=$(resolve_existing_path "$path") || return 1

  while [ "$attempt" -le "$attempts" ]; do
    output=$(onedrive_getpin_output "$resolved_path")
    if printf '%s' "$output" | grep -Fq 'cannot bootstrap namespace'; then
      echo "OneDrive /getpin bootstrap failed for $resolved_path: $output" >> "$LOG"
      printf '%s\n' "$output"
      return 2
    fi
    if ! printf '%s' "$output" | grep -Fq 'status=-2'; then
      printf '%s\n' "$output"
      return 0
    fi

    echo "OneDrive /getpin not ready for $resolved_path (attempt $attempt/$attempts): $output" >> "$LOG"
    sleep "$delay_seconds"
    attempt=$((attempt + 1))
  done

  printf '%s\n' "$output"
  return 1
}

evict_fileprovider_copy() {
  local resolved_path="$1"
  local evict_cmd
  local output=""

  evict_cmd=$(fileprovider_evict_cmd) || return 1

  if [ -n "${FILEPROVIDER_EVICT_CMD:-}" ]; then
    if output=$("$evict_cmd" "$resolved_path" 2>&1); then
      if [ -n "$output" ]; then
        printf 'FileProvider eviction for %s: %s\n' "$resolved_path" "$output" >> "$LOG"
      fi
      return 0
    fi
  else
    if output=$("$evict_cmd" -l JavaScript - "$resolved_path" <<'EOF' 2>&1
ObjC.import('Foundation');
function run(argv) {
  var url = $.NSURL.fileURLWithPath(argv[0]);
  var err = Ref();
  if (!$.NSFileManager.defaultManager.evictUbiquitousItemAtURLError(url, err)) {
    var msg = err[0] ? ObjC.unwrap(err[0].localizedDescription) : 'unknown error';
    throw new Error(msg);
  }
  return 'evicted';
}
EOF
    ); then
      if [ -n "$output" ]; then
        printf 'FileProvider eviction for %s: %s\n' "$resolved_path" "$output" >> "$LOG"
      fi
      return 0
    fi
  fi

  if [ -n "$output" ]; then
    printf 'FileProvider eviction did not evict %s: %s\n' "$resolved_path" "$output" >> "$LOG"
  fi
  return 1
}

unpin_onedrive_copy() {
  local path="$1"
  local cli=""
  local resolved_path
  local pin_state_output=""
  local ready_status=0
  local unpin_output=""
  local final_state=""
  local cli_unpinned=0

  resolved_path=$(resolve_existing_path "$path") || return 1

  if path_is_dataless "$resolved_path"; then
    return 0
  fi

  if cli=$(onedrive_cli); then
    if pin_state_output=$(wait_for_onedrive_ready "$resolved_path"); then
      ready_status=0
    else
      ready_status=$?
    fi

    if [ "$ready_status" -eq 0 ]; then
      if printf '%s' "$pin_state_output" | grep -Fq 'pin state=Unpinned'; then
        cli_unpinned=1
      else
        unpin_output=$("$cli" /unpin "$resolved_path" 2>&1 || true)
        if [ -n "$unpin_output" ]; then
          printf '%s\n' "$unpin_output" >> "$LOG"
        fi

        if path_is_dataless "$resolved_path"; then
          return 0
        fi

        final_state=$(onedrive_getpin_output "$resolved_path")
        if printf '%s' "$final_state" | grep -Fq 'pin state=Unpinned'; then
          cli_unpinned=1
        fi
      fi
    elif [ "$ready_status" -eq 2 ]; then
      echo "Skipping OneDrive /unpin for $resolved_path: vendor CLI cannot bootstrap namespace; falling back to FileProvider eviction." >> "$LOG"
    else
      echo "Skipping OneDrive /unpin for $resolved_path: provider still reports status=-2 after readiness retries." >> "$LOG"
    fi
  fi

  if path_is_dataless "$resolved_path"; then
    return 0
  fi

  if evict_fileprovider_copy "$resolved_path"; then
    return 0
  fi

  if path_is_dataless "$resolved_path" || [ "$cli_unpinned" -eq 1 ]; then
    return 0
  fi

  echo "OneDrive /unpin did not evict $resolved_path yet; final getpin output: ${final_state:-$pin_state_output}" >> "$LOG"
}

evict_hydrated_onedrive_snapshots() {
  local snap_dir="$1"
  local exclude_path="${2:-}"
  local resolved_snap_dir=""
  local resolved_exclude=""
  local candidate
  local resolved_candidate

  [ -d "$snap_dir" ] || return 0
  resolved_snap_dir=$(cd "$snap_dir" && pwd -P) || return 0
  if [ -n "$exclude_path" ]; then
    resolved_exclude=$(resolve_existing_path "$exclude_path" 2>/dev/null || printf '%s\n' "$exclude_path")
  fi

  while IFS= read -r -d '' candidate; do
    resolved_candidate=$(resolve_existing_path "$candidate" 2>/dev/null || continue)
    if [ -n "$resolved_exclude" ] && [ "$resolved_candidate" = "$resolved_exclude" ]; then
      continue
    fi
    if ! path_is_dataless "$resolved_candidate"; then
      unpin_onedrive_copy "$resolved_candidate"
    fi
  done < <(find "$resolved_snap_dir" -maxdepth 1 -type f \( -name 'codex-rollouts-*.tar.zst' -o -name 'codex-rollouts-*.tar.gz' \) -print0)
}
