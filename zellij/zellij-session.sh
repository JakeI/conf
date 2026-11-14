#!/usr/bin/env bash
# Session helpers for config.kdl. Requires Zellij 0.46+, fzf, fd and jq.
set -euo pipefail

# Same search roots/depth/exclusions as ../tmux/tmux-fzf-new-session.sh.
# Override with a newline-separated ZELLIJ_FZF_ROOTS, or edit this array.
ROOTS=(/mnt/d/val "$HOME")
if [[ -n ${ZELLIJ_FZF_ROOTS:-} ]]; then
    mapfile -t ROOTS <<< "$ZELLIJ_FZF_ROOTS"
fi
MAXDEPTH=4
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/zellij/fzf-session-roots"

notify() {
    zellij prompt notify "$1" --timeout 4s
}

confirm() {
    local answer
    printf '%s (y/n) ' "$1"
    IFS= read -r -s -n 1 answer || return 1
    printf '\n'
    [[ $answer == y || $answer == Y ]]
}

require_command() {
    command -v "$1" >/dev/null || {
        notify "Missing command: $1"
        return 1
    }
}

load_sessions() {
    local listing line name
    all_sessions=()
    sessions=()
    current=${ZELLIJ_SESSION_NAME:-}
    listing=$(zellij list-sessions --no-formatting 2>/dev/null) || listing=""
    while IFS= read -r line; do
        # Remove the final timestamp/suffix, keeping spaces in session names.
        name=${line% \[Created *}
        [[ -n $name && $name != "$line" ]] || continue
        all_sessions+=("$name")
        [[ $line != *" (current)" ]] || current=$name
        # Exited/resurrectable sessions reserve names, but aren't in the cycle.
        [[ $line == *" (EXITED - attach to resurrect)" ]] || sessions+=("$name")
    done <<< "$listing"
}

has_session() {
    local name
    for name in "${all_sessions[@]}"; do
        [[ $name != "$1" ]] || return 0
    done
    return 1
}

name_for_directory() {
    local dir=$1 name stored base i
    for name in "${all_sessions[@]}"; do
        stored=$(session_root "$name")
        if [[ $stored == "$dir" ]]; then
            printf '%s\n' "$name"
            return
        fi
    done
    base=$(basename -- "$dir" | tr '.:' '--')
    [[ -n $base && $base != / ]] || base=root
    name=$base
    i=2
    while has_session "$name"; do
        name="$base-$i"
        i=$((i + 1))
    done
    printf '%s\n' "$name"
}

session_root() {
    local root name
    if [[ -f $STATE_DIR/root-$1 ]]; then
        IFS= read -r root < "$STATE_DIR/root-$1" || true
        printf '%s\n' "$root"
        return
    fi
    # Sessions created without this helper: adopt their first terminal's cwd.
    for name in "${sessions[@]}"; do
        if [[ $name == "$1" ]]; then
            zellij --session "$name" action list-panes --json 2>/dev/null |
                jq -r '[.[] | select(.is_plugin == false) | .pane_cwd // empty][0] // empty' || true
            return
        fi
    done
}

remember_root() {
    # Session names cannot contain '/', so prefixing also makes '.'/'..' safe.
    (umask 077; mkdir -p -- "$STATE_DIR"; printf '%s\n' "$2" > "$STATE_DIR/root-$1")
}

list_directories() {
    local root path
    for root in "${ROOTS[@]}"; do
        case "$root" in
            '~'|'$HOME') root=$HOME ;;
            '~/'*) root="$HOME/${root#\~/}" ;;
            '$HOME/'*) root="$HOME/${root#\$HOME/}" ;;
        esac
        [[ -d $root ]] || continue
        printf '%s\n' "$root"
        fd --type d --max-depth "$MAXDEPTH" \
            --exclude miniconda3 --exclude node_modules . "$root" 2>/dev/null || true
    done |
        while IFS= read -r path; do
            [[ $path == / ]] || path=${path%/}
            case "$path" in
                "$HOME") path='~' ;;
                "$HOME/"*) path="~/${path#"$HOME/"}" ;;
            esac
            printf '%s\n' "$path"
        done | sort -u
}

new_session() {
    require_command fzf
    require_command fd
    require_command jq
    local dir name
    dir=$(list_directories | fzf --no-multi --prompt='dir> ' \
        --height=100% --reverse --color=border:39,prompt:39 \
        --preview='p={}; case "$p" in "~") p="$HOME";; "~"/*) p="$HOME/${p#\~/}";; esac; ls -A --color=always -- "$p" 2>/dev/null | head -50') || return 0
    [[ -n $dir ]] || return 0
    case "$dir" in
        '~') dir=$HOME ;;
        '~/'*) dir="$HOME/${dir#\~/}" ;;
    esac
    # Canonicalize and remove trailing slashes, including symlink aliases.
    dir=$(cd -- "$dir" && pwd -P)
    load_sessions
    name=$(name_for_directory "$dir")
    # switch-session creates the session when absent; never nest `attach`.
    if has_session "$name"; then
        zellij action switch-session -- "$name"
    else
        zellij action switch-session --cwd "$dir" -- "$name"
    fi
    remember_root "$name" "$dir"
}

start_session() {
    require_command jq
    local dir name
    dir=$(pwd -P)
    load_sessions
    name=$(name_for_directory "$dir")
    if [[ -n ${ZELLIJ:-} ]]; then
        # Plain `zellij` inside a pane switches, rather than nesting a client.
        if has_session "$name"; then
            zellij action switch-session -- "$name"
        else
            zellij action switch-session --cwd "$dir" -- "$name"
        fi
        remember_root "$name" "$dir"
    else
        # Record before attaching, so the fzf picker can reuse the root even
        # after a shell in this session changes directories. These are runtime
        # options, not edits to config.kdl; explicit CLI names are left alone.
        remember_root "$name" "$dir"
        exec zellij options --session-name="$name" --attach-to-session true
    fi
}

switch_session() {
    require_command fzf
    local selected
    load_sessions
    ((${#sessions[@]})) || return 0
    selected=$(printf '%s\n' "${sessions[@]}" |
        fzf --no-multi --prompt='session> ' --height=100% --reverse \
            --color=border:39,prompt:39) || return 0
    [[ -n $selected && $selected != "$current" ]] || return 0
    zellij action switch-session -- "$selected"
}

session_count() {
    load_sessions
    printf '%s running\n' "${#sessions[@]}"
}

cycle_target() {
    local delta=$1 i count=${#sessions[@]}
    ((count > 1)) || return 1
    for ((i = 0; i < count; i++)); do
        if [[ ${sessions[i]} == "$current" ]]; then
            printf '%s\n' "${sessions[(i + delta + count) % count]}"
            return
        fi
    done
    # A session that disappeared while we were listing: choose an endpoint.
    if ((delta > 0)); then
        printf '%s\n' "${sessions[0]}"
    else
        printf '%s\n' "${sessions[count - 1]}"
    fi
}

cycle_session() {
    local target
    load_sessions
    target=$(cycle_target "$1") || return 0
    zellij action switch-session -- "$target"
}

rename_session() {
    require_command jq
    local name root
    load_sessions
    [[ -n $current ]] || return 1
    name=$(zellij prompt input "Session name" --default "$current" --required) || return 0
    [[ $name != "$current" ]] || return 0
    if has_session "$name"; then
        notify "Session already exists: $name"
        return 1
    fi
    root=$(session_root "$current")
    zellij action rename-session -- "$name"
    if [[ -f $STATE_DIR/root-$current ]]; then
        mv -- "$STATE_DIR/root-$current" "$STATE_DIR/root-$name"
    elif [[ -n $root ]]; then
        remember_root "$name" "$root"
    fi
}

client_count() {
    zellij --session "$1" action list-clients |
        awk 'NR > 1 && $1 ~ /^[0-9]+$/ { n++ } END { print n+0 }'
}

kill_session() {
    local target before attempt count
    load_sessions
    [[ -n $current ]] || return 1
    confirm "kill session '$current'?" || return 0
    target=$(cycle_target 1) || {
        zellij kill-session -- "$current"
        return
    }
    before=$(client_count "$target")
    zellij action switch-session -- "$target"
    # Switching is asynchronous. Do not kill the old server until the client
    # has attached to the destination, otherwise the terminal could be closed.
    for ((attempt = 0; attempt < 50; attempt++)); do
        count=$(client_count "$target")
        if ((count > before)); then
            zellij kill-session -- "$current"
            return
        fi
        sleep 0.1
    done
    zellij --session "$target" prompt notify \
        "Session switch could not be verified; '$current' was NOT killed." --timeout 5s
    return 1
}

close_pane() {
    local pane=${ZELLIJ_ORIGIN_PANE_ID:?This command must be launched by a keybinding}
    confirm "kill pane '$pane'?" || return 0
    zellij action close-pane --pane-id "$pane"
}

close_tab() {
    require_command jq
    local tab
    tab=$(zellij action current-tab-info --json | jq -er '.tab_id')
    confirm "kill tab?" || return 0
    zellij action close-tab --tab-id "$tab"
}

reload_config() {
    local config output
    config=${ZELLIJ_CONFIG_FILE:-${ZELLIJ_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/zellij}/config.kdl}
    if output=$(zellij --config "$config" setup --check 2>&1); then
        # Zellij watches the config; touching it also supports an explicit r.
        touch -- "$config"
        notify "Config reloaded (graphics/layout changes need a new session)."
    else
        notify "Config NOT reloaded: $output"
        return 1
    fi
}

case "${1:-}" in
    start) start_session ;;
    new) new_session ;;
    switch) switch_session ;;
    count) session_count ;;
    previous) cycle_session -1 ;;
    next) cycle_session 1 ;;
    rename) rename_session ;;
    kill) kill_session ;;
    close-pane) close_pane ;;
    close-tab) close_tab ;;
    reload) reload_config ;;
    *) printf 'Usage: %s {start|new|switch|count|previous|next|rename|kill|close-pane|close-tab|reload}\n' "$0" >&2; exit 2 ;;
esac
