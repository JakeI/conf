# Plain `zellij` uses the cwd-based session name, just like the directory picker.
# Arguments (explicit names, attach, actions, --help, etc.) reach the real CLI.
function zellij() {
    if (( $# == 0 )); then
        "$HOME/conf/zellij/zellij-session.sh" start
    else
        command zellij "$@"
    fi
}
