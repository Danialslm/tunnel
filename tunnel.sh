#!/usr/bin/env bash
#
# tunnel.sh — interactive helper to create network tunnels (VXLAN, GRE, ...).
#
# Design goal: easy to maintain and extend. Every tunnel type is described by a
# small set of functions following the naming convention:
#
#     tt_<type>_desc     -> prints a one-line human description
#     tt_<type>_prompt   -> asks for type-specific parameters (sets globals)
#     tt_<type>_args     -> prints the "type ..." arguments for `ip link add`
#     tt_<type>_l2       -> exits 0 if the tunnel is L2 (bridgeable), else 1
#
# To add a new tunnel type: implement those four functions and append the type
# name to the TUNNEL_TYPES array. Nothing else needs to change.
#
# Some tunnel types (e.g. L2TPv3) aren't created via `ip link add <name> type
# ...` at all. For those, implement tt_<type>_build instead of tt_<type>_args:
#
#     tt_<type>_build    -> appends whatever CMDS_UP/CMDS_DOWN entries are
#                            needed to create/destroy the interface named $1
#
# build_commands() prefers tt_<type>_build when present, falling back to the
# generic `ip link add` path otherwise.

set -euo pipefail

# ---------------------------------------------------------------------------
# Registry of supported tunnel types. Add new ones here.
# ---------------------------------------------------------------------------
TUNNEL_TYPES=(vxlan gre gretap l2tp)

# ---------------------------------------------------------------------------
# Pretty output helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
    C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''
    C_YELLOW=''; C_BLUE=''; C_CYAN=''
fi

info()  { printf '%s==>%s %s\n' "$C_CYAN"   "$C_RESET" "$*"; }
ok()    { printf '%s ok%s %s\n' "$C_GREEN"  "$C_RESET" "$*"; }
warn()  { printf '%s !!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()   { printf '%serror%s %s\n' "$C_RED"  "$C_RESET" "$*" >&2; }
die()   { err "$@"; exit 1; }
hr()    { printf '%s%s%s\n' "$C_DIM" "----------------------------------------" "$C_RESET"; }

# Prompts read from the controlling terminal so they still work if the script's
# stdout is being captured.
_tty() { if [[ -e /dev/tty ]]; then echo /dev/tty; else echo /dev/stdin; fi; }

# ask "Question" "default" -> echoes the answer
ask() {
    local prompt=$1 default=${2-} reply tty; tty=$(_tty)
    if [[ -n $default ]]; then
        printf '%s%s%s [%s%s%s]: ' "$C_BOLD" "$prompt" "$C_RESET" "$C_GREEN" "$default" "$C_RESET" >"$tty"
    else
        printf '%s%s%s: ' "$C_BOLD" "$prompt" "$C_RESET" >"$tty"
    fi
    read -r reply <"$tty" || true
    echo "${reply:-$default}"
}

# ask_required "Question" "default" -> loops until non-empty
ask_required() {
    local prompt=$1 default=${2-} val
    while :; do
        val=$(ask "$prompt" "$default")
        [[ -n $val ]] && { echo "$val"; return; }
        warn "A value is required."
    done
}

# ask_yn "Question" "y|n" -> returns 0 for yes, 1 for no
ask_yn() {
    local prompt=$1 default=${2:-n} reply tty; tty=$(_tty)
    local hint='[y/N]'; [[ ${default,,} == y ]] && hint='[Y/n]'
    while :; do
        printf '%s%s%s %s ' "$C_BOLD" "$prompt" "$C_RESET" "$hint" >"$tty"
        read -r reply <"$tty" || true
        reply=${reply:-$default}
        case ${reply,,} in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *) warn "Please answer y or n." ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Environment detection
# ---------------------------------------------------------------------------
detect_iface() { ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}'; }

detect_ip() {
    # IP of the interface used for the default route.
    local dev=${1:-$(detect_iface)}
    [[ -n $dev ]] && ip -o -4 addr show dev "$dev" 2>/dev/null \
        | awk '{print $4}' | cut -d/ -f1 | head -n1
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        die "This script must be run as root (try: sudo $0)."
    fi
}

require_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"; }

link_exists() { ip link show "$1" >/dev/null 2>&1; }

# ===========================================================================
# Tunnel type definitions
# ===========================================================================

# --- VXLAN -----------------------------------------------------------------
tt_vxlan_desc() { echo "VXLAN — L2 over UDP, needs a VNI (bridgeable)"; }
tt_vxlan_l2()   { return 0; }
tt_vxlan_prompt() {
    VNI=$(ask_required "  VXLAN VNI (network id)" "100")
    DSTPORT=$(ask "  UDP dst port" "4789")
    UNDERLAY_DEV=$(ask "  Underlay device" "$(detect_iface)")
}
tt_vxlan_args() {
    printf 'vxlan id %s local %s remote %s dstport %s' \
        "$VNI" "$LOCAL_IP" "$REMOTE_IP" "$DSTPORT"
    [[ -n ${UNDERLAY_DEV:-} ]] && printf ' dev %s' "$UNDERLAY_DEV"
    return 0
}

# --- GRE (L3) --------------------------------------------------------------
tt_gre_desc() { echo "GRE — L3 point-to-point tunnel (not bridgeable)"; }
tt_gre_l2()   { return 1; }
tt_gre_prompt() {
    GRE_TTL=$(ask "  TTL" "255")
    GRE_KEY=$(ask "  Key (optional, blank for none)" "")
}
tt_gre_args() {
    printf 'gre local %s remote %s ttl %s' "$LOCAL_IP" "$REMOTE_IP" "$GRE_TTL"
    [[ -n ${GRE_KEY:-} ]] && printf ' key %s' "$GRE_KEY"
    return 0
}

# --- GRETAP (L2 GRE) -------------------------------------------------------
tt_gretap_desc() { echo "GRETAP — L2 GRE tunnel (bridgeable)"; }
tt_gretap_l2()   { return 0; }
tt_gretap_prompt() {
    GRE_TTL=$(ask "  TTL" "255")
    GRE_KEY=$(ask "  Key (optional, blank for none)" "")
}
tt_gretap_args() {
    printf 'gretap local %s remote %s ttl %s' "$LOCAL_IP" "$REMOTE_IP" "$GRE_TTL"
    [[ -n ${GRE_KEY:-} ]] && printf ' key %s' "$GRE_KEY"
    return 0
}

# --- L2TPv3 (L2 Ethernet pseudowire) ----------------------------------------
# Unlike the types above, L2TPv3 is not created with `ip link add type ...`;
# it goes through `ip l2tp add tunnel` + `ip l2tp add session`, so this type
# implements tt_l2tp_build instead of tt_l2tp_args.
tt_l2tp_desc() { echo "L2TPv3 — static L2 Ethernet pseudowire over IP/UDP (bridgeable)"; }
tt_l2tp_l2()   { return 0; }
tt_l2tp_prompt() {
    L2TP_TUNNEL_ID=$(ask_required "  Tunnel ID" "1")
    L2TP_PEER_TUNNEL_ID=$(ask_required "  Peer tunnel ID" "$L2TP_TUNNEL_ID")
    L2TP_SESSION_ID=$(ask_required "  Session ID" "1")
    L2TP_PEER_SESSION_ID=$(ask_required "  Peer session ID" "$L2TP_SESSION_ID")
    L2TP_ENCAP=$(ask "  Encapsulation (udp|ip)" "udp")
    if [[ $L2TP_ENCAP == udp ]]; then
        L2TP_UDP_SPORT=$(ask "  UDP source port" "5000")
        L2TP_UDP_DPORT=$(ask "  UDP dest port" "5000")
    fi
}
tt_l2tp_build() {
    local name=$1
    local tunnel_cmd="ip l2tp add tunnel tunnel_id $L2TP_TUNNEL_ID peer_tunnel_id $L2TP_PEER_TUNNEL_ID encap $L2TP_ENCAP local $LOCAL_IP remote $REMOTE_IP"
    if [[ $L2TP_ENCAP == udp ]]; then
        tunnel_cmd+=" udp_sport $L2TP_UDP_SPORT udp_dport $L2TP_UDP_DPORT"
    fi
    CMDS_UP+=("$tunnel_cmd")
    CMDS_UP+=("ip l2tp add session name $name tunnel_id $L2TP_TUNNEL_ID session_id $L2TP_SESSION_ID peer_session_id $L2TP_PEER_SESSION_ID")

    # Deleting the session also removes its netdev; then drop the tunnel.
    CMDS_DOWN+=("ip l2tp del session tunnel_id $L2TP_TUNNEL_ID session_id $L2TP_SESSION_ID")
    CMDS_DOWN+=("ip l2tp del tunnel tunnel_id $L2TP_TUNNEL_ID")
}

# ===========================================================================
# Core flow
# ===========================================================================

choose_type() {
    info "Available tunnel types:" >&2
    local i=1
    for t in "${TUNNEL_TYPES[@]}"; do
        printf '  %s%d)%s %-8s %s%s%s\n' \
            "$C_BOLD" "$i" "$C_RESET" "$t" "$C_DIM" "$("tt_${t}_desc")" "$C_RESET" >&2
        ((i++))
    done
    local choice
    while :; do
        choice=$(ask "Select type (1-${#TUNNEL_TYPES[@]} or name)" "1")
        # by number
        if [[ $choice =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#TUNNEL_TYPES[@]} )); then
            echo "${TUNNEL_TYPES[$((choice-1))]}"; return
        fi
        # by name
        for t in "${TUNNEL_TYPES[@]}"; do
            [[ $choice == "$t" ]] && { echo "$t"; return; }
        done
        warn "Invalid selection: $choice"
    done
}

# Build the list of `ip` commands to bring the tunnel up. Populates the global
# array CMDS_UP and CMDS_DOWN.
build_commands() {
    local type=$1 name=$2
    CMDS_UP=(); CMDS_DOWN=()

    if declare -F "tt_${type}_build" >/dev/null 2>&1; then
        "tt_${type}_build" "$name"
    else
        local link_args; link_args=$("tt_${type}_args")
        CMDS_UP+=("ip link add $name type $link_args")
        CMDS_DOWN+=("ip link del $name")
    fi

    if [[ -n ${TUN_MTU:-} ]]; then
        CMDS_UP+=("ip link set $name mtu $TUN_MTU")
    fi
    CMDS_UP+=("ip link set $name up")

    if [[ -n ${BRIDGE_NAME:-} ]]; then
        # The tunnel becomes a bridge port, so the address belongs on the
        # bridge itself — an address left on an enslaved port is inert.
        CMDS_UP+=("ip link show $BRIDGE_NAME >/dev/null 2>&1 || ip link add $BRIDGE_NAME type bridge")
        CMDS_UP+=("ip link set $BRIDGE_NAME up")
        CMDS_UP+=("ip link set $name master $BRIDGE_NAME")
        if [[ -n ${TUN_ADDR:-} ]]; then
            CMDS_UP+=("ip addr add $TUN_ADDR dev $BRIDGE_NAME")
        fi
    elif [[ -n ${TUN_ADDR:-} ]]; then
        CMDS_UP+=("ip addr add $TUN_ADDR dev $name")
    fi
    # The bridge itself may be shared with other tunnels, so it's left alone
    # on teardown — only the tunnel's own CMDS_DOWN entries run.
}

run_commands() {
    local c
    for c in "${CMDS_UP[@]}"; do
        printf '%s   $%s %s\n' "$C_DIM" "$C_RESET" "$c"
        eval "$c"
    done
}

# ---------------------------------------------------------------------------
# systemd unit generation
# ---------------------------------------------------------------------------
create_systemd() {
    local name=$1
    local script="/usr/local/sbin/tunnel-${name}.sh"
    local unit="/etc/systemd/system/tunnel-${name}.service"

    {
        echo '#!/usr/bin/env bash'
        echo '# Generated by tunnel.sh — do not edit by hand.'
        echo 'set -e'
        echo 'case "${1:-up}" in'
        echo 'up)'
        printf '    %s\n' "${CMDS_UP[@]}"
        echo '    ;;'
        echo 'down)'
        printf '    %s\n' "${CMDS_DOWN[@]}"
        echo '    ;;'
        echo 'esac'
    } >"$script"
    chmod +x "$script"
    ok "Wrote helper script: $script"

    cat >"$unit" <<EOF
[Unit]
Description=Tunnel ${name} (managed by tunnel.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${script} up
ExecStop=${script} down

[Install]
WantedBy=multi-user.target
EOF
    ok "Wrote systemd unit: $unit"

    systemctl daemon-reload
    if ask_yn "Enable tunnel-${name}.service to start on boot?" y; then
        systemctl enable "tunnel-${name}.service"
        ok "Enabled tunnel-${name}.service"
    fi
}

# ===========================================================================
# main
# ===========================================================================
main() {
    require_cmd ip
    require_root

    printf '%s%s tunnel.sh — network tunnel setup %s\n' "$C_BOLD" "$C_BLUE" "$C_RESET"
    hr

    # 1. Tunnel name
    TUN_NAME=$(ask_required "Tunnel name (interface)" "tun0")
    if link_exists "$TUN_NAME"; then
        die "Interface '$TUN_NAME' already exists. Choose another name or delete it first."
    fi

    # 2. Tunnel type
    TUN_TYPE=$(choose_type)
    info "Selected: $TUN_TYPE"

    # 3. Endpoints (local IP auto-detected)
    hr
    info "Endpoint configuration"
    local auto_local; auto_local=$(detect_ip || true)
    LOCAL_IP=$(ask_required "  Local (this host) IP" "$auto_local")
    REMOTE_IP=$(ask_required "  Remote peer IP" "")

    # 4. Type-specific parameters
    "tt_${TUN_TYPE}_prompt"

    # 5. Address / MTU on the tunnel
    hr
    TUN_ADDR=$(ask_required "  Tunnel IP address with prefix (e.g. 10.0.0.1/24)" "")
    TUN_MTU=$(ask "  MTU (blank for default)" "")

    # 6. Optional bridge
    hr
    BRIDGE_NAME=""
    if "tt_${TUN_TYPE}_l2"; then
        if ask_yn "Add $TUN_NAME to a bridge?" n; then
            BRIDGE_NAME=$(ask_required "  Bridge name" "br0")
        fi
    else
        info "$TUN_TYPE is an L3 tunnel; bridging not applicable — skipping."
    fi

    # 7. Build and review
    build_commands "$TUN_TYPE" "$TUN_NAME"
    hr
    info "The following commands will be executed:"
    local c; for c in "${CMDS_UP[@]}"; do printf '     %s%s%s\n' "$C_YELLOW" "$c" "$C_RESET"; done
    hr

    if ! ask_yn "Proceed?" y; then
        die "Aborted by user."
    fi

    run_commands
    ok "Tunnel '$TUN_NAME' is up."

    # 8. Optional systemd persistence
    hr
    if ask_yn "Create a systemd service so this persists across reboots?" n; then
        create_systemd "$TUN_NAME"
    else
        warn "Not persistent — the tunnel will be gone after a reboot."
    fi

    hr
    ok "Done."
    echo "  Inspect with: ${C_BOLD}ip -d link show $TUN_NAME${C_RESET}"
    echo "  Remove with:"
    for c in "${CMDS_DOWN[@]}"; do echo "    ${C_BOLD}${c}${C_RESET}"; done
}

main "$@"
