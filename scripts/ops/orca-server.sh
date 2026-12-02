#!/usr/bin/env bash

set -euo pipefail
umask 077

root="${ORCA_SERVER_HOME:-$HOME/.local/share/orca-server}"
unit="${ORCA_SERVER_UNIT:-orca-server.service}"
port="${ORCA_SERVER_PORT:-6768}"
releases="$root/releases"
pending="$root/pending"
api="https://api.github.com/repos/stablyai/orca/releases"
download="https://github.com/stablyai/orca/releases/download"
export ORCA_USER_DATA_PATH="$root/profile"
export ORCA_SERVE_RUNTIME=orcad

fail() {
    echo "Orca: $*" >&2
    exit 1
}

tailscale_address() {
    local address
    address=$(tailscale ip -4) || return 1
    [[ "$address" =~ ^100\.([0-9]+)\.[0-9]+\.[0-9]+$ ]] || return 1
    (( BASH_REMATCH[1] >= 64 && BASH_REMATCH[1] <= 127 )) || return 1
    printf '%s\n' "$address"
}

current_version() {
    local target
    target=$(readlink "$root/current") || return 1
    [[ "$target" =~ ^releases/(v[0-9]+\.[0-9]+\.[0-9]+)$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

check_health() {
    local version="$1" address
    address=$(tailscale_address) || return 1
    systemctl --user is-active --quiet "$unit" || return 1
    nc -z -w 1 "$address" "$port" 2>/dev/null || return 1
    timeout 4 "$root/current/bin/orca-ide" status --environment local --json 2>/dev/null |
        jq -e --arg version "${version#v}" '
            .ok == true and .result.runtime.state == "ready" and
            .result.runtime.reachable == true and .result.runtime.appVersion == $version
        ' >/dev/null
}

start_and_check() {
    local version="$1" attempt
    systemctl --user reset-failed "$unit" 2>/dev/null || true
    systemctl --user start "$unit" || return 1
    for ((attempt = 0; attempt < 30; attempt++)); do
        if check_health "$version"; then
            return 0
        fi
        sleep 1
    done
    echo "Orca: $version did not become ready" >&2
    return 1
}

select_release() {
    local version="$1"
    ln -sfn "releases/$version" "$stage/current" || return 1
    mv -Tf "$stage/current" "$root/current"
}

sync_profile() {
    # The terminal daemon lives in its own systemd scope and survives server restarts.
    rsync -a --checksum --delete --no-specials --no-devices \
        --exclude='/daemon/' --exclude='/terminal-history/' "$1/" "$2/"
}

rollback() {
    local old failed
    old=$(cat "$pending/previous") || return 1
    failed=$(cat "$pending/candidate") || return 1
    systemctl --user stop "$unit" || return 1
    sync_profile "$pending/profile" "$ORCA_USER_DATA_PATH" || return 1
    if [[ -n "$old" ]]; then
        select_release "$old" || return 1
        start_and_check "$old" || return 1
        echo "Orca: restored $old and its pre-update profile after $failed failed"
    else
        rm -f "$root/current" || return 1
        echo "Orca: restored the profile from before first installation of $failed"
    fi
    touch "$root/failed/$failed" || return 1
    finish_transaction
}

finish_transaction() {
    # Rename before cleanup so an interrupted deletion cannot leave a partial backup.
    mv -T "$pending" "$stage/completed-transaction"
}

cleanup_update() {
    local status=$?
    trap - EXIT HUP INT TERM
    if (( status != 0 )); then
        if [[ -d "$pending" ]]; then
            rollback || echo "Orca: recovery incomplete; retained $pending for the next run" >&2
        elif [[ -n "$restart_old" ]]; then
            start_and_check "$restart_old" ||
                echo "Orca: could not restart $restart_old after the update stopped" >&2
        fi
    fi
    rm -rf -- "$stage"
    exit "$status"
}

fetch() {
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --retry 2 --connect-timeout 10 --max-time 180 "$@"
}

stage_release() {
    local release="$1" name="$2" digest="$3" manifest_digest actual
    fetch -o "$stage/$name" "$download/$release/$name"
    fetch -o "$stage/sums" "$download/$release/orca-server-sha256sums.txt"
    manifest_digest=$(awk -v name="$name" '$2 == name {print $1}' "$stage/sums")
    [[ "$manifest_digest" == "$digest" ]] || fail "release checksums disagree for $release"
    printf '%s  %s\n' "$digest" "$stage/$name" | sha256sum --check --status ||
        fail "SHA-256 verification failed for $release"

    mkdir "$stage/release"
    tar -xzf "$stage/$name" --strip-components=1 -C "$stage/release"
    actual=$(timeout 10 "$stage/release/bin/orca-ide" --version)
    [[ "$actual" == "${release#v}" ]] || fail "unexpected executable version: $actual"
}

prune_releases() {
    local current="$1" previous="$2" directory path pid version
    local -A in_use=()
    while read -r pid; do
        path=$(readlink "/proc/$pid/exe") || continue
        if [[ "$path" == "$releases/"*/* ]]; then
            path="${path#"$releases/"}"
            in_use["${path%%/*}"]=1
        fi
    done < <(ps -u "$(id -u)" -o pid=)

    for directory in "$releases"/v*; do
        [[ -d "$directory" ]] || continue
        version="${directory##*/}"
        [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
        if [[ "$version" == "$current" || "$version" == "$previous" ]] ||
            [[ -n "${in_use[$version]:-}" ]]; then
            continue
        fi
        rm -rf -- "$directory"
    done
}

update() {
    local requested="${1:-}" endpoint=latest metadata release name digest old="" arch
    restart_old=""
    if [[ -n "$requested" ]]; then
        [[ "$requested" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "expected a tag such as v1.4.287"
        endpoint="tags/$requested"
    fi
    case "$(uname -m)" in
        x86_64) arch=x64 ;;
        aarch64) arch=arm64 ;;
        *) fail "unsupported architecture" ;;
    esac
    name="orca-server-linux-$arch.tar.gz"

    install -d -m 700 "$root" "$releases" "$ORCA_USER_DATA_PATH" "$root/failed"
    exec 9>"$root/update.lock"
    flock -n 9 || fail "another update is already running"
    find "$root" -mindepth 1 -maxdepth 1 -type d -name '.update.????????' -exec rm -rf -- {} +
    stage=$(mktemp -d "$root/.update.XXXXXXXX")
    trap cleanup_update EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ -d "$pending" ]]; then
        echo "Orca: recovering an interrupted update"
        rollback || fail "could not recover the interrupted update"
        trap - EXIT HUP INT TERM
        rm -rf -- "$stage"
        return
    fi
    if [[ -e "$root/current" || -L "$root/current" ]]; then
        old=$(current_version) || fail "invalid current release link"
    fi

    metadata=$(fetch -H 'Accept: application/vnd.github+json' "$api/$endpoint")
    release=$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name' <<<"$metadata") ||
        fail "could not read a stable release"
    [[ "$release" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid upstream release tag"
    if [[ -n "$requested" && "$release" != "$requested" ]]; then
        fail "upstream returned a different tag"
    fi
    if [[ -n "$old" && "$(printf '%s\n' "$old" "$release" | sort -V | tail -n 1)" == "$old" ]]; then
        echo "Orca: $old is already up to date (upstream $release)"
    elif [[ -z "$requested" && -e "$root/failed/$release" ]]; then
        echo "Orca: skipping $release after a previous failure; an explicit tag can retry it"
    else
        digest=$(jq -er --arg name "$name" '.assets[] | select(.name == $name) | .digest' <<<"$metadata")
        [[ "$digest" =~ ^sha256:([[:xdigit:]]{64})$ ]] || fail "missing GitHub SHA-256 for $name"
        stage_release "$release" "$name" "${BASH_REMATCH[1]}"
        # Only a version newer than the current one reaches this point. Replace any
        # staged copy of that version with the freshly verified artifact when retrying.
        if [[ ! -e "$releases/$release" ]]; then
            mv -T "$stage/release" "$releases/$release"
        else
            mv -T "$releases/$release" "$stage/previous-candidate"
            mv -T "$stage/release" "$releases/$release"
        fi

        tailscale_address >/dev/null || fail "Tailscale IPv4 is unavailable; postponing the update"
        restart_old="$old"
        systemctl --user stop "$unit"
        mkdir -p "$stage/transaction/profile"
        printf '%s\n' "$old" >"$stage/transaction/previous"
        printf '%s\n' "$release" >"$stage/transaction/candidate"
        sync_profile "$ORCA_USER_DATA_PATH" "$stage/transaction/profile"
        mv -T "$stage/transaction" "$pending"
        select_release "$release"
        start_and_check "$release" || fail "activation of $release failed"
        finish_transaction
        restart_old=""
        rm -f "$root/failed/$release"
        echo "Orca: $release is active and ready"
        prune_releases "$release" "$old"
    fi

    trap - EXIT HUP INT TERM
    rm -rf -- "$stage"
}

install_service() {
    local repo agent_bin codex
    repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
    local config="${XDG_CONFIG_HOME:-$HOME/.config}"
    install -D -m 755 "$0" "$HOME/.local/libexec/orca-server"
    install -D -m 644 "$repo/systemd/user/orca-server.service" "$config/systemd/user/orca-server.service"
    install -D -m 644 "$repo/systemd/user/orca-server-update.service" "$config/systemd/user/orca-server-update.service"
    install -D -m 644 "$repo/systemd/user/orca-server-update.timer" "$config/systemd/user/orca-server-update.timer"
    codex=$(command -v codex || true)
    agent_bin="${codex%/*}"
    if [[ "$agent_bin" =~ ^/[a-zA-Z0-9_./-]+$ && ! -e "$config/orca-server/environment" ]]; then
        install -d -m 700 "$config/orca-server"
        printf 'ORCA_SERVER_AGENT_BIN_DIR=%s\n' "$agent_bin" >"$config/orca-server/environment"
    fi
    systemctl --user daemon-reload
    "$HOME/.local/libexec/orca-server" update "$@"
    systemctl --user enable --now orca-server.service
    "$HOME/.local/libexec/orca-server" health
    systemctl --user enable --now orca-server-update.timer
}

case "${1:-}" in
    install|update)
        action="$1"
        shift
        (( $# <= 1 )) || fail "usage: $0 $action [release-tag]"
        if [[ "$action" == install ]]; then install_service "$@"; else update "$@"; fi
        ;;
    serve)
        # Refuse to open a possibly half-migrated profile after an interrupted update.
        if [[ -d "$pending" ]] && flock -n "$root/update.lock" true; then
            fail "interrupted update awaiting recovery"
        fi
        address=$(tailscale_address) || fail "Tailscale IPv4 is unavailable"
        if [[ -n "${ORCA_SERVER_AGENT_BIN_DIR:-}" ]]; then
            export PATH="$ORCA_SERVER_AGENT_BIN_DIR:$PATH"
        fi
        exec "$root/current/bin/orca-ide" serve --supervise --no-pairing --refuse-public \
            --bind "$address" --pairing-address "$address" --port "$port"
        ;;
    health)
        version=$(current_version) || fail "no current release"
        check_health "$version" || fail "$version is not ready"
        echo "Orca: $version is ready on $(tailscale_address):$port"
        ;;
    pair)
        shift
        address=$(tailscale_address) || fail "Tailscale IPv4 is unavailable"
        exec "$root/current/bin/orca-ide" pair --environment local --address "$address" "$@"
        ;;
    *)
        fail "usage: $0 {install [release-tag]|update [release-tag]|health|pair [--mobile]}"
        ;;
esac
