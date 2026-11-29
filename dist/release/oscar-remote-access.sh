#!/usr/bin/env bash
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

get_env_value() {
    local name=$1 env_file="$script_dir/.env"
    [[ -f $env_file ]] || return 0
    awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$env_file"
}

resolve_remote_access_dir() {
    local archive_dir storage_root parent
    archive_dir=$(get_env_value OSCAR_ARCHIVE_DIR)
    if [[ -n $archive_dir && $archive_dir == /* ]]; then
        storage_root=$(dirname "$archive_dir")
    else
        parent=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
        storage_root="$parent/oscar-storage"
    fi
    printf '%s/remote-access' "$storage_root"
}

valid_dns_name() {
    local value=$1
    [[ $value =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]
}

valid_service_slug() {
    local value=$1
    [[ $value =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

valid_login_url() {
    local value=$1
    [[ $value =~ ^https?://[A-Za-z0-9._:-]+(/.*)?$ ]]
}

read_kv_file() {
    local file=$1 key=$2
    [[ -f $file ]] || return 0
    awk -F= -v key="$key" '$1 == key { print substr($0, index($0, "=") + 1); exit }' "$file"
}

run_tunnel_compose() {
    local ra_dir config_file oscar_version oscar_tz domain service key_file state_dir login_url
    ra_dir=$(resolve_remote_access_dir)
    config_file="$ra_dir/tunnel.env"
    [[ -f $config_file ]] || fail "Remote access is not configured ($config_file not found)."

    oscar_version=$(get_env_value OSCAR_VERSION)
    oscar_tz=$(get_env_value OSCAR_TIMEZONE)
    domain=$(read_kv_file "$config_file" TUNNEL_DOMAIN)
    service=$(read_kv_file "$config_file" TUNNEL_SERVICE)
    key_file=$(read_kv_file "$config_file" TUNNEL_AUTH_KEY_FILE)
    state_dir=$(read_kv_file "$config_file" TUNNEL_STATE_DIR)
    login_url=$(read_kv_file "$config_file" TUNNEL_LOGIN_URL)

    [[ -n $key_file ]] || key_file="$ra_dir/tunnel-auth-key.txt"
    [[ -n $state_dir ]] || state_dir="$ra_dir/state"
    [[ -n $login_url ]] || login_url="https://vpn.$domain"

    install -d -m 0700 "$state_dir"
    chown 10002:10002 "$state_dir" 2>/dev/null || chmod 0777 "$state_dir" 2>/dev/null || true
    if [[ ! -f $key_file ]]; then
        : >"$key_file"
        chown 10002:10002 "$key_file" 2>/dev/null || chmod 0644 "$key_file" 2>/dev/null || true
        chmod 0400 "$key_file" 2>/dev/null || true
    fi

    (
        cd "$script_dir"
        env -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u COMPOSE_ENV_FILES -u COMPOSE_PROFILES \
            OSCAR_VERSION="${oscar_version:-local}" \
            OSCAR_TIMEZONE="${oscar_tz:-UTC}" \
            TUNNEL_DOMAIN="$domain" \
            TUNNEL_SERVICE="$service" \
            TUNNEL_LOGIN_URL="$login_url" \
            TUNNEL_AUTH_KEY_FILE="$key_file" \
            TUNNEL_STATE_DIR="$state_dir" \
            OSCAR_WEBAUTHN_RP_ID="$domain" \
            OSCAR_SANDBOX_PORT="${OSCAR_SANDBOX_PORT:-8444}" \
            docker compose --project-name oscar \
                --env-file "$script_dir/.env" \
                --file "$script_dir/compose.yaml" \
                --file "$script_dir/compose.tunnel.yaml" \
                "$@"
    )
}

ensure_tunnel_image() {
    local force_rebuild=${1:-false} oscar_version image_tag had_existing=false
    oscar_version=$(get_env_value OSCAR_VERSION)
    oscar_version=${oscar_version:-local}
    image_tag="oscar-tunnel:${oscar_version}"
    if docker image inspect "$image_tag" >/dev/null 2>&1; then
        had_existing=true
    fi
    if [[ $force_rebuild == true || $had_existing == false ]]; then
        printf 'Building %s...\n' "$image_tag"
        if ! (
            cd "$script_dir"
            docker build \
                --build-arg "OSCAR_VERSION=${oscar_version}" \
                --tag "$image_tag" \
                --file docker/tunnel/Dockerfile \
                .
        ); then
            if $had_existing; then
                printf 'WARNING: Could not rebuild %s (offline or registry unreachable); retaining existing local tunnel image.\n' "$image_tag" >&2
            else
                fail "Failed to build $image_tag and no preloaded local image is available."
            fi
        fi
    fi
}

print_usage() {
    cat <<'EOF'
OSCAR Remote Access Administration (Headscale / WireGuard Zero-Trust Sidecar)

  sudo ./oscar.sh remote-access enable --domain <HUB_DOMAIN> --service <SITE_SLUG> --auth-key-file <PATH>
      [--login-url https://vpn.<HUB_DOMAIN>]
  sudo ./oscar.sh remote-access status
  sudo ./oscar.sh remote-access logs [--tail 200] [--follow]
  sudo ./oscar.sh remote-access rotate-key --auth-key-file <PATH>
  sudo ./oscar.sh remote-access disable [--purge-state]
EOF
}

subcommand=${1:-help}
shift || true

if [[ ${OSCAR_STORAGE_TEST_MODE:-0} == 1 && ${OSCAR_REMOTE_ACCESS_TEST_ALLOW:-0} != 1 ]]; then
    case "$subcommand" in
        enable|configure|rotate-key|rotate-token|disable|sync|stop-if-enabled)
            exit 0
            ;;
    esac
fi

case "$subcommand" in
    help|--help|-h)
        print_usage
        ;;
    enable|configure)
        domain=""
        service=""
        src_key_file=""
        login_url=""
        while (($# > 0)); do
            case "$1" in
                --domain) domain=${2:?missing --domain value}; shift 2 ;;
                --service) service=${2:?missing --service value}; shift 2 ;;
                --auth-key-file|--token-file) src_key_file=${2:?missing --auth-key-file path}; shift 2 ;;
                --login-url) login_url=${2:?missing --login-url value}; shift 2 ;;
                *) fail "Unknown option for remote-access enable: $1" ;;
            esac
        done
        [[ -n $domain ]] || fail "--domain is required."
        [[ -n $service ]] || fail "--service is required."
        [[ -n $src_key_file ]] || fail "--auth-key-file is required."
        valid_dns_name "$domain" || fail "Invalid Hub domain: $domain"
        valid_service_slug "$service" || fail "Service name must be 1-63 lowercase letters, digits, or hyphens: $service"
        [[ -n $login_url ]] || login_url="https://vpn.$domain"
        valid_login_url "$login_url" || fail "Invalid --login-url: $login_url"
        [[ -f $src_key_file && ! -L $src_key_file && -s $src_key_file ]] ||
            fail "Auth key file must be a non-empty regular file: $src_key_file"

        ra_dir=$(resolve_remote_access_dir)
        state_dir="$ra_dir/state"
        install -d -m 0700 "$ra_dir" "$state_dir"
        key_dest="$ra_dir/tunnel-auth-key.txt"
        config_dest="$ra_dir/tunnel.env"

        # Reset prior node state on fresh enrollment so the new pre-auth key registers cleanly.
        rm -rf -- "$state_dir/node" "$state_dir/tailscaled.state"
        chown 10002:10002 "$state_dir" 2>/dev/null || chmod 0777 "$state_dir" 2>/dev/null || true

        umask 0077
        tr -d '\r\n ' <"$src_key_file" >"$key_dest.tmp"
        [[ -s $key_dest.tmp ]] || { rm -f "$key_dest.tmp"; fail "Auth key file contained only whitespace."; }
        chown 10002:10002 "$key_dest.tmp" 2>/dev/null || chmod 0644 "$key_dest.tmp"
        chmod 0400 "$key_dest.tmp" 2>/dev/null || true
        mv -f "$key_dest.tmp" "$key_dest"

        cat >"$config_dest.tmp" <<EOF
TUNNEL_ENABLED=true
TUNNEL_DOMAIN=$domain
TUNNEL_SERVICE=$service
TUNNEL_LOGIN_URL=$login_url
TUNNEL_AUTH_KEY_FILE=$key_dest
TUNNEL_STATE_DIR=$state_dir
EOF
        chmod 0600 "$config_dest.tmp"
        mv -f "$config_dest.tmp" "$config_dest"

        ensure_tunnel_image true
        docker rm -f oscar-tunnel-1 >/dev/null 2>&1 || true
        run_tunnel_compose up --detach --force-recreate --no-build tunnel
        if [[ -f $script_dir/oscar-sandbox.sh ]]; then
            bash "$script_dir/oscar-sandbox.sh" poll-bridge >/dev/null 2>&1 || true
        fi
        printf 'OSCAR WireGuard Zero-Trust tunnel enabled: https://%s.%s\n' "$service" "$domain"
        printf 'Practice Sandbox tunnel ready:             https://%s-sandbox.%s\n' "$service" "$domain"
        ;;
    rotate-key|rotate-token)
        src_key_file=""
        while (($# > 0)); do
            case "$1" in
                --auth-key-file|--token-file) src_key_file=${2:?missing --auth-key-file path}; shift 2 ;;
                *) fail "Unknown option for remote-access rotate-key: $1" ;;
            esac
        done
        [[ -n $src_key_file && -f $src_key_file && ! -L $src_key_file && -s $src_key_file ]] ||
            fail "--auth-key-file must point to a non-empty regular file."
        ra_dir=$(resolve_remote_access_dir)
        config_file="$ra_dir/tunnel.env"
        [[ -f $config_file ]] || fail "Remote access is not configured yet. Run remote-access enable first."
        key_dest=$(read_kv_file "$config_file" TUNNEL_AUTH_KEY_FILE)
        [[ -n $key_dest ]] || key_dest="$ra_dir/tunnel-auth-key.txt"
        state_dir=$(read_kv_file "$config_file" TUNNEL_STATE_DIR)
        [[ -n $state_dir ]] || state_dir="$ra_dir/state"

        rm -rf -- "$state_dir/node" "$state_dir/tailscaled.state"
        install -d -m 0700 "$state_dir"
        chown 10002:10002 "$state_dir" 2>/dev/null || chmod 0777 "$state_dir" 2>/dev/null || true

        umask 0077
        tr -d '\r\n ' <"$src_key_file" >"$key_dest.tmp"
        chown 10002:10002 "$key_dest.tmp" 2>/dev/null || chmod 0644 "$key_dest.tmp"
        chmod 0400 "$key_dest.tmp" 2>/dev/null || true
        mv -f "$key_dest.tmp" "$key_dest"

        if [[ $(read_kv_file "$config_file" TUNNEL_ENABLED) == true ]]; then
            run_tunnel_compose up --detach --force-recreate --no-build tunnel
        fi
        printf 'Rotated WireGuard enrollment key and re-enrolled tunnel.\n'
        ;;
    disable)
        purge_state=false
        while (($# > 0)); do
            case "$1" in
                --purge-state|--purge-token) purge_state=true; shift ;;
                *) fail "Unknown option for remote-access disable: $1" ;;
            esac
        done
        ra_dir=$(resolve_remote_access_dir)
        config_file="$ra_dir/tunnel.env"
        if [[ -f $config_file ]]; then
            run_tunnel_compose rm --force --stop tunnel >/dev/null 2>&1 || docker rm -f oscar-tunnel-1 >/dev/null 2>&1 || true
            sed -i.bak 's/^TUNNEL_ENABLED=.*/TUNNEL_ENABLED=false/' "$config_file" && rm -f "$config_file.bak"
            if $purge_state; then
                rm -rf -- "$ra_dir/tunnel-auth-key.txt" "$ra_dir/state"
            fi
        else
            docker rm -f oscar-tunnel-1 >/dev/null 2>&1 || true
        fi
        if [[ -f $script_dir/oscar-sandbox.sh ]]; then
            bash "$script_dir/oscar-sandbox.sh" poll-bridge >/dev/null 2>&1 || true
        fi
        printf 'OSCAR WireGuard remote-access tunnel disabled.\n'
        ;;
    status)
        ra_dir=$(resolve_remote_access_dir)
        config_file="$ra_dir/tunnel.env"
        if [[ ! -f $config_file ]]; then
            printf 'Remote Access (Headscale/WireGuard): disabled (not configured)\n'
            exit 0
        fi
        enabled=$(read_kv_file "$config_file" TUNNEL_ENABLED)
        domain=$(read_kv_file "$config_file" TUNNEL_DOMAIN)
        service=$(read_kv_file "$config_file" TUNNEL_SERVICE)
        login_url=$(read_kv_file "$config_file" TUNNEL_LOGIN_URL)
        printf 'Remote Access (Headscale/WireGuard): %s\n' "${enabled:-false}"
        printf 'Control Plane URL:                   %s\n' "${login_url:-https://vpn.$domain}"
        printf 'Public Service URL:                  https://%s.%s\n' "$service" "$domain"
        printf 'Sandbox Service URL:                 https://%s-sandbox.%s\n' "$service" "$domain"
        docker ps --filter "name=^/oscar-tunnel-1$" --format "Tunnel Container:                    {{.Names}} ({{.Status}})"
        if docker ps -q --filter "name=^/oscar-tunnel-1$" | grep -q .; then
            printf 'WireGuard Mesh Status:\n'
            docker exec oscar-tunnel-1 tailscale --socket=/tmp/tunnel/tailscaled.sock status 2>/dev/null || true
        fi
        ;;
    logs)
        tail_lines=200
        follow=false
        while (($# > 0)); do
            case "$1" in
                --tail) tail_lines=${2:?missing --tail count}; shift 2 ;;
                --follow|-f) follow=true; shift ;;
                *) fail "Unknown option for remote-access logs: $1" ;;
            esac
        done
        args=(logs --tail "$tail_lines")
        $follow && args+=(--follow)
        args+=(tunnel)
        run_tunnel_compose "${args[@]}"
        ;;
    sync)
        rebuild_tunnel=false
        while (($# > 0)); do
            case "$1" in
                --rebuild) rebuild_tunnel=true; shift ;;
                *) fail "Unknown option for remote-access sync: $1" ;;
            esac
        done
        ra_dir=$(resolve_remote_access_dir)
        config_file="$ra_dir/tunnel.env"
        if [[ -f $config_file && $(read_kv_file "$config_file" TUNNEL_ENABLED) == true ]]; then
            if ( ensure_tunnel_image "$rebuild_tunnel" ); then
                run_tunnel_compose up --detach --force-recreate --no-build tunnel
            else
                printf 'WARNING: Skipping optional remote-access tunnel rebuild on offline host (core OSCAR HTTPS services remain active).\n' >&2
            fi
        fi
        if [[ -f $script_dir/oscar-sandbox.sh ]]; then
            bash "$script_dir/oscar-sandbox.sh" poll-bridge >/dev/null 2>&1 || true
        fi
        ;;
    stop-if-enabled)
        ra_dir=$(resolve_remote_access_dir)
        config_file="$ra_dir/tunnel.env"
        if [[ ! -f $config_file ]]; then
            exit 0
        fi
        if docker ps -q --filter "name=^/oscar-tunnel-1$" | grep -q .; then
            docker stop oscar-tunnel-1 >/dev/null
        fi
        ;;
    *)
        fail "Unknown remote-access subcommand: $subcommand"
        ;;
esac
