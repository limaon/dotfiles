#!/usr/bin/env bash

# @file kitty_project.sh
# @brief Create and delete projects with persistent Kitty sessions.

set -eEuo pipefail

readonly PROJECTS_DIR="${HOME}/Projects"
readonly SESSIONS_DIR="${HOME}/.config/kitty/sessions/managed-projects"
readonly TEMP_SESSIONS_DIR='/tmp/kitty-sessions'
readonly SESSION_TEMPLATE="$(dirname -- "${BASH_SOURCE[0]}")/../templates/project.kitty-session"

# @description Keep an error visible before closing the script's tab.
# Captures $? on entry and exits with that status after reading Enter.
# @noargs
# @stdin Enter to dismiss the error.
# @stderr Operation failure message and prompt.
on_error() {
  local status=$?
  printf '\nOperation failed. Press Enter.' >&2
  read -r || true
  exit "${status}"
}

# @description Display an error and wait before closing the script's tab.
# @arg $1 string Error message.
# @stdin Enter to dismiss the error.
# @stderr Error message and prompt.
# @exitcode 1 Exits after displaying the error.
fail() {
  printf '%s\n' "$1" >&2
  read -r -p 'Press Enter.' || true
  exit 1
}

# @description Send a command to the current Kitty instance.
# Reads KITTY_LISTEN_ON when set and propagates Kitty's exit status.
# @arg $@ string[] Kitty remote-control command and arguments.
# @stdout Kitty command output.
# @stderr Kitty command errors.
# @exitcode 0 Kitty command succeeded.
rc() {
  if [[ -n "${KITTY_LISTEN_ON:-}" ]]; then
    kitty @ --to "${KITTY_LISTEN_ON}" "$@"
  else
    kitty @ "$@"
  fi
}

# @description Prompt for a project and create/reopen or permanently delete it.
# Creates/removes files under PROJECTS_DIR and SESSIONS_DIR.
# Command failures propagate their exit status through the error handler.
# @arg $1 string Action: new or delete.
# @stdin Project name; Enter to dismiss an error or cancel an empty name.
# @stdout Kitty command output.
# @stderr Interactive prompts and errors.
# @exitcode 0 Operation succeeded or input was canceled.
# @exitcode 1 Invalid action, project name, or project state.
main() {
  local name project session confirmation snapshot os_id current_session cwd
  local plan next_session close_match file
  local session_names=() temporary_sessions=()
  trap on_error ERR

  case "${1:-}" in
    new)
      while true; do
        read -r -p 'Write the project name: ' name || return 0
        [[ -n "${name}" ]] || return 0
        if [[ ! "${name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
          fail 'Use unaccented letters, numbers, hyphens or underscores.'
        fi
        project="${PROJECTS_DIR}/${name}"
        if [[ -d "${project}" && ! -L "${project}" ]]; then
          read -r -p 'This project already exists, do you want to open (y/n)? ' confirmation || return 0
          case "${confirmation}" in
            y|Y) break ;;
            *)
              printf '\033[2J\033[H'
              continue
              ;;
          esac
        fi
        break
      done
      ;;
    delete)
      command -v jq >/dev/null || fail 'jq is not installed.'
      [[ "${KITTY_WINDOW_ID:-}" =~ ^[0-9]+$ ]] \
        || fail 'Run this action from Kitty.'
      snapshot="$(rc ls)"
      os_id="$(jq -er --argjson id "${KITTY_WINDOW_ID}" '
        .[] | select(any(.tabs[].windows[]; .id == $id)) | .id
      ' <<<"${snapshot}")"
      current_session="$(jq -r --argjson id "${KITTY_WINDOW_ID}" '
        .[].tabs[].windows[] | select(.id == $id) | .session_name // ""
      ' <<<"${snapshot}")"
      cwd="$(pwd -P)"
      if [[ "${current_session}" == project-* &&
            -f "${SESSIONS_DIR}/${current_session}.kitty-session" ]]; then
        name="${current_session#project-}"
      elif [[ "${cwd}" == "${PROJECTS_DIR}/"* ]]; then
        name="${cwd#"${PROJECTS_DIR}/"}"
        name="${name%%/*}"
      else
        fail 'The current session is not a project under ~/Projects/.'
      fi
      ;;
    *)
      printf 'Usage: %s new|delete\n' "$0" >&2
      return 1
      ;;
  esac

  [[ -n "${name}" ]] || return 0
  if [[ ! "${name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
    fail 'Use unaccented letters, numbers, hyphens or underscores.'
  fi

  project="${PROJECTS_DIR}/${name}"
  session="${SESSIONS_DIR}/project-${name}.kitty-session"
  [[ ! -L "${PROJECTS_DIR}" && ! -L "${SESSIONS_DIR}" ]] \
    || fail 'The projects or sessions directory is a symbolic link.'
  if [[ -L "${project}" || -L "${session}" ]]; then
    fail 'The project or its session file is a symbolic link.'
  fi

  case "$1" in
    new)
      mkdir -p -- "${PROJECTS_DIR}" "${SESSIONS_DIR}"
      if [[ -f "${session}" && -d "${project}" ]]; then
        rc action goto_session "${session}"
        return 0
      fi

      # An existing directory was explicitly accepted above. Preserve its
      # contents and create a session file if it does not have one yet.
      if [[ ( -e "${project}" && ! -d "${project}" ) || -e "${session}" ]]; then
        fail 'A folder or session with this name exists. Choose another name.'
      fi

      if [[ ! -d "${project}" ]]; then
        mkdir -- "${project}"
      fi
      sed "s/@PROJECT_NAME@/${name}/g" "${SESSION_TEMPLATE}" >"${session}"

      rc action goto_session "${session}"
      ;;
    delete)
      if [[ ! -d "${project}" ]]; then
        fail 'Project directory not found.'
      fi

      printf 'Project: %s\n' "${project}"
      read -r -p 'Are you realy want to delete this project? (y/n): ' confirmation || return 0
      [[ "${confirmation}" == y || "${confirmation}" == Y ]] || return 0

      # Match saved paths exactly: a name prefix can belong to another project.
      session_names=("project-${name}")
      for file in "${TEMP_SESSIONS_DIR}/"*.kitty-session; do
        [[ -f "${file}" && ! -L "${file}" ]] || continue
        if grep -Fxq -- "cd ${project}" "${file}" ||
           grep -Fxq -- "cd ~/Projects/${name}" "${file}"; then
          temporary_sessions+=("${file}")
          file="${file##*/}"
          session_names+=("${file%.kitty-session}")
        fi
      done
      # Capture the return destination before closing anything. Scope the
      # operation to the OS window where the shortcut was invoked.
      snapshot="$(rc ls)"
      plan="$(jq -c --argjson os "${os_id}" \
        --argjson helper "${KITTY_WINDOW_ID}" --arg project "${project}" \
        --argjson sessions "$(printf '%s\n' "${session_names[@]}" | jq -R . | jq -s .)" '
        [.[] | select(.id == $os) | .tabs[].windows[]] |
        map(. + {remove: (
          .id == $helper or
          (.session_name as $s | $sessions | index($s) != null) or
          ((.cwd // "") == $project) or
          ((.cwd // "") | startswith($project + "/"))
        )}) as $windows |
        [$windows[] | select(.remove | not) |
          select((.session_name // "") != "")] |
        sort_by(.last_focused_at // 0) | last as $next |
        {
          next: ($next.session_name // ""),
          close: ([$windows[] | select(.remove or $next == null) |
            "id:\(.id)"] | join(" or "))
        }
      ' <<<"${snapshot}")"
      next_session="$(jq -r '.next' <<<"${plan}")"
      close_match="$(jq -r '.close' <<<"${plan}")"
      [[ -n "${close_match}" ]] || fail 'Could not identify the project windows.'

      # Recheck the deletion boundary after the interactive confirmation.
      [[ ! -L "${PROJECTS_DIR}" && ! -L "${project}" &&
         "$(realpath -e -- "${project}")" == "${project}" ]] \
        || fail 'The project path changed or resolves outside ~/Projects/.'
      cd -- "${HOME}"
      rm -rf -- "${project}"
      rm -f -- "${session}"
      if (( ${#temporary_sessions[@]} )); then
        rm -f -- "${temporary_sessions[@]}"
      fi

      if [[ -n "${next_session}" ]]; then
        rc action goto_session "${next_session}"
      fi
      # One final request includes the prompt itself, so it cannot interrupt
      # cleanup halfway through. With no other session, close this OS window.
      rc close-window --ignore-no-match --match "${close_match}"
      ;;
  esac
}

main "$@"
