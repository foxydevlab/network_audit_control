#!/usr/bin/env bash
# ==============================================================================
# NetGuard (netguard.sh) v3 - Zero-Daemon Network Audit & Control (Manjaro)
# Tailored for: KDE Plasma (Wayland + Konsole Multi-Tab Snapshots),
#               Dual-Stack IPv4/IPv6, Docker-safe nftables, SIMPLE vs ADMIN
# ==============================================================================

set -u
shopt -s extglob

# --- Runtime & State Paths (Zero system pollution) ---
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/netguard"
BACKUP_DIR="$STATE_DIR/backups"
SNAP_DIR="$STATE_DIR/snapshots"
mkdir -p "$STATE_DIR" "$BACKUP_DIR" "$SNAP_DIR"

# --- Session Tracking & Tab Sequence Counter ---
declare -a PAUSED_UNITS=()
declare -a STOPPED_PIDS=()
declare -a BLOCKED_IPS=()
SESSION_NFT_ACTIVE=0
MODE="SIMPLE"
SNAP_SEQ=0

# --- Colors & Styling ---
if [[ -t 1 ]]; then
    C_RESET=$'\e[0m'
    C_BOLD=$'\e[1m'
    C_DIM=$'\e[2m'
    C_RED=$'\e[31m'
    C_GREEN=$'\e[32m'
    C_YELLOW=$'\e[33m'
    C_BLUE=$'\e[34m'
    C_CYAN=$'\e[36m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""
fi

# ==============================================================================
# CLEANUP & SESSION SAFETY TRAP
# ==============================================================================
cleanup() {
    local did_cleanup=0

    # 1. Resume any SIGSTOP-frozen processes
    if (( ${#STOPPED_PIDS[@]} > 0 )); then
        for pid in "${STOPPED_PIDS[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then
                kill -CONT "$pid" 2>/dev/null || sudo kill -CONT "$pid" 2>/dev/null || true
                did_cleanup=1
            fi
        done
    fi

    # 2. Restart any temporarily paused systemd units/timers
    if (( ${#PAUSED_UNITS[@]} > 0 )); then
        for unit in "${PAUSED_UNITS[@]}"; do
            sudo systemctl start "$unit" 2>/dev/null || true
            did_cleanup=1
        done
    fi

    # 3. Drop ephemeral session nftables table (leaves persistent no-net untouched)
    if (( SESSION_NFT_ACTIVE == 1 )); then
        sudo nft delete table inet netguard_session 2>/dev/null || true
        did_cleanup=1
    fi

    if (( did_cleanup == 1 )); then
        echo -e "\n${C_GREEN}[NetGuard] Session state restored (unfrozen PIDs, resumed timers, cleared session blocks).${C_RESET}"
    fi
}
trap cleanup EXIT INT TERM

# ==============================================================================
# HELPER FUNCTIONS
# ==============================================================================
pause_prompt() {
    echo ""
    read -rp "${C_DIM}Press [Enter] to return...${C_RESET}" _
}

require_sudo() {
    if ! sudo -n true 2>/dev/null; then
        echo -e "${C_YELLOW}[!] Administrator privileges required.${C_RESET}"
        sudo -v || return 1
        # Flush any residual TTY state after password entry
        stty sane 2>/dev/null || true
        printf "\r\033[K"
    fi
    return 0
}

# Spawn immutable snapshot in a brand-new Konsole tab inside the SAME window
open_snapshot_tab() {
    local tab_title="$1"
    local snap_file="$2"

    # Keep colors when viewing inside a terminal tab
    if command -v konsole >/dev/null 2>&1 && [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
        nohup konsole --new-tab -p "tabtitle=${tab_title}" -e bash -c '
            cat "$1"
            echo ""
            printf "\e[2m================================================================\e[0m\n"
            printf "\e[36mSnapshot saved at: %s\e[0m\n" "$1"
            read -rp "Press [Enter] or Ctrl+W to close this tab..." _
        ' _ "$snap_file" >/dev/null 2>&1 &
        disown
        echo -e "${C_GREEN}[TAB OPENED] '${tab_title}' opened in a new Konsole tab.${C_RESET}"
        sleep 0.25
    else
        # Fallback if running outside GUI/Konsole (e.g. TTY/SSH)
        clear
        cat "$snap_file"
        pause_prompt
    fi
}

# Resolve real app name from PID (handles interpreters, custom AI partitions, Flatpak)
resolve_app_name() {
    local pid="$1"
    local comm="" exe=""

    [[ -r "/proc/$pid/comm" ]] && comm=$(<"/proc/$pid/comm")
    [[ -L "/proc/$pid/exe" ]] && exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)

    if [[ -r "/proc/$pid/cmdline" ]]; then
        mapfile -d '' -t args < "/proc/$pid/cmdline" 2>/dev/null || true
        if (( ${#args[@]} > 0 )); then
            case "${comm,,}" in
                python*|bash|sh|zsh|node|deno|bun|java|ruby|perl|bwrap|flatpak*)
                    local arg
                    for arg in "${args[@]:1}"; do
                        [[ "$arg" == -* ]] && continue
                        if [[ "$arg" == /* || "$arg" == *.* ]]; then
                            local base="${arg##*/}"
                            if [[ "$arg" == /mnt/* || "$arg" == /run/media/* || "$arg" == /opt/* || "$arg" == /srv/* ]]; then
                                echo "${base} [Partition:${arg%/*}]"
                            else
                                echo "${base} (${comm})"
                            fi
                            return
                        fi
                    done
                    ;;
            esac
        fi
    fi

    if [[ -n "$exe" && ( "$exe" == /mnt/* || "$exe" == /run/media/* ) ]]; then
        echo "${comm:-${exe##*/}} [Partition:${exe%/*}]"
        return
    fi

    echo "${comm:-unknown}"
}

is_local_addr() {
    local addr="$1"
    addr="${addr#[}"
    addr="${addr%]}"
    addr="${addr%%%*}"

    case "$addr" in
        127.*|::1|0.0.0.0|::|\*|localhost) return 0 ;;
        10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 0 ;;
        fe80:*|fc*|fd*) return 0 ;;
        *) return 1 ;;
    esac
}
# ==============================================================================
# MODULE 1: SEE WHAT'S CONNECTED (Spawns New Konsole Tab per Check)
# ==============================================================================
module_connections() {
    local ss_cmd="ss -tunap"
    local scope_label="SIMPLE MODE (User-Space Sockets Only — Switch to ADMIN for Root/System PIDs)"

    if [[ "$MODE" == "ADMIN" ]]; then
        require_sudo || { pause_prompt; return; }
        ss_cmd="sudo ss -tunap"
        scope_label="ADMIN MODE (Full System + Root + User Visibility)"
    fi

    ((SNAP_SEQ++))
    local ts
    ts=$(date +"%H:%M:%S")
    local snap_file="$SNAP_DIR/conn_$(date +%Y%m%d_%H%M%S)_$$_${SNAP_SEQ}.txt"
    local tab_title="NetGuard #${SNAP_SEQ} [${MODE} ${ts}]"

    declare -A wan_active_count=()
    declare -A wan_active_sample=()
    declare -A wan_lingering_count=()
    declare -A wan_lingering_sample=()
    local -a lan_lines=()

    while IFS= read -r line; do
        [[ "$line" == Netid* || -z "$line" ]] && continue
        local proto state recvq sendq local_ep peer_ep proc_info
        read -r proto state recvq sendq local_ep peer_ep proc_info <<< "$line"

        local peer_ip="${peer_ep%:*}"
        local local_ip="${local_ep%:*}"

        local pid="-" app=""
        if [[ "$proc_info" =~ pid=([0-9]+) ]]; then
            pid="${BASH_REMATCH[1]}"
            app=$(resolve_app_name "$pid")
        else
            [[ "$MODE" == "SIMPLE" ]] && continue
            app="[kernel/system]"
        fi

        if ( is_local_addr "$peer_ip" && is_local_addr "$local_ip" ) || \
           ( is_local_addr "$peer_ip" && [[ "$state" == "LISTEN" || "$state" == "UNCONN" ]] ); then
            local entry
            printf -v entry "%-5s %-11s %-7s %-42s -> %-42s %s" \
                "$proto" "$state" "$pid" "$local_ep" "$peer_ep" "$app"
            lan_lines+=("$entry")
        else
            local raw_remote_ip="${peer_ep%:*}"
            local group_key="${proto}|${state}|${pid}|${raw_remote_ip}|${app}"

            case "$state" in
                TIME-WAIT|FIN-WAIT-1|FIN-WAIT-2|CLOSE-WAIT|CLOSING|LAST-ACK)
                    wan_lingering_count["$group_key"]=$(( ${wan_lingering_count["$group_key"]:-0} + 1 ))
                    wan_lingering_sample["$group_key"]="${proto}|${state}|${pid}|${local_ep}|${peer_ep}|${app}"
                    ;;
                *)
                    wan_active_count["$group_key"]=$(( ${wan_active_count["$group_key"]:-0} + 1 ))
                    wan_active_sample["$group_key"]="${proto}|${state}|${pid}|${local_ep}|${peer_ep}|${app}"
                    ;;
            esac
        fi
    done < <($ss_cmd 2>/dev/null)

    # Write full, unclipped snapshot to its own immutable file
    {
        printf "\e[1m\e[36m=== NETGUARD SNAPSHOT #%d | %s | %s ===\e[0m\n" "$SNAP_SEQ" "$MODE" "$ts"
        printf "\e[2m%s\e[0m\n\n" "$scope_label"

        printf "\e[1m\e[31m[ ACTIVE EXTERNAL / WAN CONNECTIONS (%d unique flows) ]\e[0m\n" "${#wan_active_count[@]}"
        printf "\e[2m%-5s %-11s %-7s %-42s    %-42s %s\e[0m\n" "PROTO" "STATE" "PID" "LOCAL" "REMOTE" "APPLICATION"
        if (( ${#wan_active_count[@]} == 0 )); then
            printf "  \e[32mNone — zero active external WAN connections.\e[0m\n"
        else
            local key
            for key in "${!wan_active_count[@]}"; do
                IFS='|' read -r p st id l_ep r_ep ap <<< "${wan_active_sample[$key]}"
                local cnt="${wan_active_count[$key]}"
                local suffix=""
                (( cnt > 1 )) && suffix=" \e[33m(x${cnt})\e[0m"
                printf "  %-5s %-11s %-7s %-42s -> %-42s %s%b\n" "$p" "$st" "$id" "$l_ep" "$r_ep" "$ap" "$suffix"
            done
        fi

        if (( ${#wan_lingering_count[@]} > 0 )); then
            printf "\n\e[1m\e[33m[ CLOSING / LINGERING EXTERNAL SOCKETS (%d unique) ]\e[0m\n" "${#wan_lingering_count[@]}"
            printf "\e[2m%-5s %-11s %-7s %-42s    %-42s %s\e[0m\n" "PROTO" "STATE" "PID" "LOCAL" "REMOTE" "APPLICATION"
            local key
            for key in "${!wan_lingering_count[@]}"; do
                IFS='|' read -r p st id l_ep r_ep ap <<< "${wan_lingering_sample[$key]}"
                local cnt="${wan_lingering_count[$key]}"
                local suffix=""
                (( cnt > 1 )) && suffix=" (x${cnt})"
                printf "  \e[2m%-5s %-11s %-7s %-42s -> %-42s %s%s\e[0m\n" "$p" "$st" "$id" "$l_ep" "$r_ep" "$ap" "$suffix"
            done
        fi

        printf "\n\e[1m\e[32m[ LOCAL / LOOPBACK / AI & LAN SOCKETS (%d) ]\e[0m\n" "${#lan_lines[@]}"
        printf "\e[2m%-5s %-11s %-7s %-42s    %-42s %s\e[0m\n" "PROTO" "STATE" "PID" "LOCAL" "PEER" "APPLICATION"
        if (( ${#lan_lines[@]} == 0 )); then
            printf "  None\n"
        else
            printf "  %s\n" "${lan_lines[@]}"
        fi
    } > "$snap_file"

    open_snapshot_tab "$tab_title" "$snap_file"
}
# ==============================================================================
# MODULE 2: PAUSE BACKGROUND DOWNLOADS & UPDATE TIMERS
# ==============================================================================
module_pause_updates() {
    clear
    echo -e "${C_BOLD}${C_CYAN}=== MODULE 2: PAUSE BACKGROUND DOWNLOADS & TIMERS ===${C_RESET}"
    echo -e "${C_DIM}Paused units automatically resume when NetGuard exits.${C_RESET}\n"

    local -a candidates=(
        "pamac-cleancache.timer|SAFE TO PAUSE|Pamac package cache cleanup timer"
        "pamac-mirrorlist.timer|SAFE TO PAUSE|Pamac mirrorlist refresh timer"
        "archlinux-keyring-wkd-sync.timer|SAFE TO PAUSE|PGP keyring background sync"
        "man-db.timer|SAFE TO PAUSE|Manual page index background update"
        "updatedb.timer|SAFE TO PAUSE|Plocate filesystem indexing timer"
        "pamac-daemon.service|CAUTION - APP HELPER|Pamac GUI/tray backend daemon"
        "packagekit.service|CAUTION - APP HELPER|KDE Discover / PackageKit backend"
    )

    local -a active_units=()
    local idx=1

    for item in "${candidates[@]}"; do
        IFS='|' read -r unit safety desc <<< "$item"
        local state
        state=$(systemctl is-active "$unit" 2>/dev/null || echo "inactive")
        local tag_color="$C_GREEN"
        [[ "$safety" == CAUTION* ]] && tag_color="$C_YELLOW"

        printf "  %d) %-34s [%s] ${tag_color}[%s]${C_RESET}\n     ${C_DIM}%s${C_RESET}\n" \
            "$idx" "$unit" "$state" "$safety" "$desc"
        active_units+=("$unit|$state")
        ((idx++))
    done

    echo ""
    echo -e "  ${C_BOLD}A)${C_RESET} Pause ALL active [SAFE TO PAUSE] timers"
    echo -e "  ${C_BOLD}R)${C_RESET} Resume all units paused in this session (${#PAUSED_UNITS[@]} currently paused)"
    echo -e "  ${C_BOLD}0)${C_RESET} Back"
    echo ""
    read -rp "Select option: " choice

    case "${choice^^}" in
        0|"") return ;;
        A)
            require_sudo || { pause_prompt; return; }
            for item in "${candidates[@]}"; do
                IFS='|' read -r unit safety _ <<< "$item"
                if [[ "$safety" == "SAFE TO PAUSE" ]] && systemctl is-active --quiet "$unit" 2>/dev/null; then
                    sudo systemctl stop "$unit" && PAUSED_UNITS+=("$unit")
                    echo -e "${C_YELLOW}Paused: $unit${C_RESET}"
                fi
            done
            pause_prompt
            ;;
        R)
            require_sudo || { pause_prompt; return; }
            for unit in "${PAUSED_UNITS[@]}"; do
                sudo systemctl start "$unit" 2>/dev/null || true
                echo -e "${C_GREEN}Resumed: $unit${C_RESET}"
            done
            PAUSED_UNITS=()
            pause_prompt
            ;;
        +([0-9]))
            if (( choice >= 1 && choice <= ${#active_units[@]} )); then
                IFS='|' read -r unit state <<< "${active_units[$((choice-1))]}"
                require_sudo || { pause_prompt; return; }
                if [[ "$state" == "active" ]]; then
                    sudo systemctl stop "$unit" && PAUSED_UNITS+=("$unit")
                    echo -e "${C_YELLOW}Paused $unit (will auto-resume on exit).${C_RESET}"
                else
                    sudo systemctl start "$unit"
                    echo -e "${C_GREEN}Started $unit.${C_RESET}"
                fi
            fi
            pause_prompt
            ;;
    esac
}

# ==============================================================================
# MODULE 3: LAUNCH APP OFFLINE (Isolated Network Namespace)
# ==============================================================================
module_launch_offline() {
    clear
    echo -e "${C_BOLD}${C_CYAN}=== MODULE 3: LAUNCH APP OFFLINE (ISOLATED NAMESPACE) ===${C_RESET}"
    echo -e "${C_DIM}Runs app inside private unshare -r -n (only private loopback exists; zero WAN/LAN).${C_RESET}"
    echo -e "${C_DIM}Preserves KDE Wayland display variables for GUI apps.${C_RESET}\n"

    read -rp "Enter command or full path to executable (or '0' to cancel): " app_cmd
    [[ -z "$app_cmd" || "$app_cmd" == "0" ]] && return

    if [[ "$app_cmd" == flatpak\ run* ]]; then
        local fp_args="${app_cmd#flatpak run }"
        echo -e "${C_GREEN}Launching Flatpak with --unshare=network...${C_RESET}"
        nohup flatpak run --unshare=network $fp_args >/dev/null 2>&1 &
        disown
        echo -e "${C_GREEN}[OK] Launched isolated Flatpak in background.${C_RESET}"
        pause_prompt
        return
    fi

    echo -e "${C_GREEN}Launching inside isolated user+net namespace with private loopback up...${C_RESET}"
    nohup unshare -r -n bash -c "ip link set lo up 2>/dev/null || true; exec $app_cmd" >/dev/null 2>&1 &
    disown
    echo -e "${C_GREEN}[OK] Launched '$app_cmd' completely offline (PID: $!).${C_RESET}"
    pause_prompt
}
# ==============================================================================
# MODULE 4: ADMIN LIVE CONTROL (Freeze / Kill / Session IP Block)
# ==============================================================================
ensure_session_nft() {
    if (( SESSION_NFT_ACTIVE == 0 )); then
        require_sudo || return 1
        sudo nft -f - << 'NFT'
table inet netguard_session {
    set blocked_v4 {
        type ipv4_addr
        flags interval
    }
    set blocked_v6 {
        type ipv6_addr
        flags interval
    }
    chain output {
        type filter hook output priority -10; policy accept;
        ip daddr @blocked_v4 counter drop
        ip6 daddr @blocked_v6 counter drop
    }
    chain input {
        type filter hook input priority -10; policy accept;
        ip saddr @blocked_v4 counter drop
        ip6 saddr @blocked_v6 counter drop
    }
}
NFT
        SESSION_NFT_ACTIVE=1
    fi
}

module_admin_control() {
    while true; do
        clear
        echo -e "${C_BOLD}${C_RED}=== MODULE 4: ADMIN LIVE PROCESS & IP CONTROL ===${C_RESET}"
        echo -e "${C_DIM}All freezes (SIGSTOP) and nftables IP blocks auto-revert when NetGuard exits.${C_RESET}"
        echo -e "${C_DIM}Active Session -> Frozen PIDs: ${#STOPPED_PIDS[@]} | Blocked IPs: ${#BLOCKED_IPS[@]}${C_RESET}\n"

        echo "  1) Freeze a Process by PID (SIGSTOP)"
        echo "  2) Unfreeze a Frozen Process by PID (SIGCONT)"
        echo "  3) Terminate / Kill a Process by PID (SIGTERM / SIGKILL)"
        echo "  4) Block a Remote IP/CIDR for this Session (Dual-Stack IPv4/IPv6 nftables)"
        echo "  5) View Active Session Blocks & Frozen PIDs (New Tab)"
        echo "  C) Open Fresh Full Connections Snapshot (New Tab)"
        echo "  0) Back"
        echo ""
        read -rp "Select action: " act

        case "${act^^}" in
            0|"") return ;;
            C)
                module_connections
                ;;
            1)
                read -rp "Enter PID to freeze: " pid
                [[ ! "$pid" =~ ^[0-9]+$ ]] && continue
                if kill -STOP "$pid" 2>/dev/null || (require_sudo && sudo kill -STOP "$pid"); then
                    STOPPED_PIDS+=("$pid")
                    echo -e "${C_YELLOW}[FROZEN] PID $pid ($(resolve_app_name "$pid")) suspended.${C_RESET}"
                else
                    echo -e "${C_RED}Failed to freeze PID $pid.${C_RESET}"
                fi
                pause_prompt
                ;;
            2)
                read -rp "Enter PID to unfreeze: " pid
                [[ ! "$pid" =~ ^[0-9]+$ ]] && continue
                if kill -CONT "$pid" 2>/dev/null || (require_sudo && sudo kill -CONT "$pid"); then
                    echo -e "${C_GREEN}[RESUMED] PID $pid is running again.${C_RESET}"
                fi
                pause_prompt
                ;;
            3)
                read -rp "Enter PID to kill: " pid
                [[ ! "$pid" =~ ^[0-9]+$ ]] && continue
                read -rp "Send 1) Graceful SIGTERM or 2) Immediate SIGKILL? " sig
                local flag="-TERM"
                [[ "$sig" == "2" ]] && flag="-KILL"
                if kill "$flag" "$pid" 2>/dev/null || (require_sudo && sudo kill "$flag" "$pid"); then
                    echo -e "${C_RED}[KILLED] Sent $flag to PID $pid.${C_RESET}"
                else
                    echo -e "${C_RED}Could not signal PID $pid.${C_RESET}"
                fi
                pause_prompt
                ;;
            4)
                read -rp "Enter IPv4 or IPv6 address/CIDR to block (session-only): " ip
                [[ -z "$ip" ]] && continue
                ensure_session_nft || { pause_prompt; continue; }
                if [[ "$ip" == *:* ]]; then
                    if sudo nft add element inet netguard_session blocked_v6 "{ $ip }" 2>/dev/null; then
                        BLOCKED_IPS+=("$ip")
                        echo -e "${C_RED}[BLOCKED IPv6] $ip dropped in both directions for this session.${C_RESET}"
                    else
                        echo -e "${C_RED}Invalid IPv6 address/CIDR.${C_RESET}"
                    fi
                else
                    if sudo nft add element inet netguard_session blocked_v4 "{ $ip }" 2>/dev/null; then
                        BLOCKED_IPS+=("$ip")
                        echo -e "${C_RED}[BLOCKED IPv4] $ip dropped in both directions for this session.${C_RESET}"
                    else
                        echo -e "${C_RED}Invalid IPv4 address/CIDR.${C_RESET}"
                    fi
                fi
                pause_prompt
                ;;
            5)
                ((SNAP_SEQ++))
                local ts
                ts=$(date +"%H:%M:%S")
                local snap_file="$SNAP_DIR/session_$(date +%Y%m%d_%H%M%S)_$$_${SNAP_SEQ}.txt"
                {
                    printf "\e[1m\e[31m=== NETGUARD SESSION CONTROL STATE #%d (%s) ===\e[0m\n\n" "$SNAP_SEQ" "$ts"
                    printf "\e[1mFrozen PIDs in session:\e[0m %s\n" "${STOPPED_PIDS[*]:-None}"
                    printf "\e[1mBlocked IPs in session:\e[0m %s\n\n" "${BLOCKED_IPS[*]:-None}"
                    if (( SESSION_NFT_ACTIVE == 1 )); then
                        sudo nft list table inet netguard_session 2>/dev/null || true
                    else
                        printf "No active nftables session table.\n"
                    fi
                } > "$snap_file"
                open_snapshot_tab "NetGuard Session #${SNAP_SEQ}" "$snap_file"
                ;;
        esac
    done
}
# ==============================================================================
# MODULE 5: PERMANENT OFFLINE GROUP ('no-net') & KDE .DESKTOP GENERATOR
# ==============================================================================
module_permanent_nonet() {
    while true; do
        clear
        echo -e "${C_BOLD}${C_CYAN}=== MODULE 5: PERMANENT OFFLINE GROUP ('no-net') ===${C_RESET}"
        echo -e "${C_DIM}Blocks WAN (IPv4+IPv6) for group 'no-net' via nftables skgid while keeping${C_RESET}"
        echo -e "${C_DIM}Loopback (127.0.0.1/::1) and LAN (192.168.x.x) accessible for local AI/KDE.${C_RESET}\n"

        local grp_status="${C_RED}NOT CONFIGURED${C_RESET}"
        getent group no-net >/dev/null 2>&1 && grp_status="${C_GREEN}EXISTS ($(getent group no-net | cut -d: -f3))${C_RESET}"

        local svc_status="${C_RED}INACTIVE${C_RESET}"
        systemctl is-active --quiet netguard-nonet.service 2>/dev/null && svc_status="${C_GREEN}ACTIVE (Docker-Safe Persistent)${C_RESET}"

        echo -e "  Group 'no-net' : $grp_status"
        echo -e "  Firewall Rule  : $svc_status\n"

        echo "  1) Install / Repair Persistent 'no-net' Group & Dual-Stack nftables Service"
        echo "  2) Create Offline KDE Menu Launcher (.desktop) for an App"
        echo "  3) Run a Command Right Now under 'no-net' Group"
        echo "  4) Remove Persistent 'no-net' Firewall Service"
        echo "  0) Back"
        echo ""
        read -rp "Select option: " opt

        case "$opt" in
            0|"") return ;;
            1)
                require_sudo || { pause_prompt; continue; }
                getent group no-net >/dev/null 2>&1 || sudo groupadd no-net
                sudo usermod -aG no-net "$USER"
                sudo mkdir -p /etc/nftables.d

                sudo tee /etc/nftables.d/netguard-nonet.nft >/dev/null << 'NFT'
table inet netguard_nonet {
    chain output {
        type filter hook output priority -5; policy accept;
        meta skgid "no-net" oifname "lo" accept
        meta skgid "no-net" ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
        meta skgid "no-net" ip6 daddr { ::1/128, fe80::/10, fc00::/7 } accept
        meta skgid "no-net" counter drop
    }
}
NFT

                sudo tee /etc/systemd/system/netguard-nonet.service >/dev/null << 'UNIT'
[Unit]
Description=NetGuard Persistent no-net Group Firewall Rules
After=network-pre.target docker.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/nft -f /etc/nftables.d/netguard-nonet.nft
ExecReload=/usr/bin/nft -f /etc/nftables.d/netguard-nonet.nft
ExecStop=/usr/bin/nft delete table inet netguard_nonet

[Install]
WantedBy=multi-user.target
UNIT

                sudo systemctl daemon-reload
                sudo systemctl enable --now netguard-nonet.service
                echo -e "${C_GREEN}[OK] Persistent 'no-net' rule active and enabled across reboots & Docker restarts.${C_RESET}"
                echo -e "${C_YELLOW}Note: Log out and back in once if 'sg no-net' prompts for a group password.${C_RESET}"
                pause_prompt
                ;;
            2)
                read -rp "App Display Name (e.g., My Offline Tool): " app_name
                read -rp "Full Executable Command/Path: " exec_path
                [[ -z "$app_name" || -z "$exec_path" ]] && continue

                local slug
                slug=$(echo "${app_name,,}" | tr -cs 'a-z0-9' '-')
                local desktop_file="$HOME/.local/share/applications/netguard-offline-${slug}.desktop"

                cat << DESKTOP > "$desktop_file"
[Desktop Entry]
Type=Application
Name=${app_name} (Offline)
Comment=Launched without internet via NetGuard no-net group
Exec=sg no-net -c "${exec_path}"
Icon=network-offline
Terminal=false
Categories=Utility;
DESKTOP
                chmod +x "$desktop_file"
                command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 >/dev/null 2>&1 || true
                echo -e "${C_GREEN}[OK] Created KDE menu launcher: $desktop_file${C_RESET}"
                pause_prompt
                ;;
            3)
                read -rp "Command to run under 'no-net': " cmd
                [[ -z "$cmd" ]] && continue
                sg no-net -c "$cmd"
                pause_prompt
                ;;
            4)
                require_sudo || { pause_prompt; continue; }
                sudo systemctl disable --now netguard-nonet.service 2>/dev/null || true
                sudo rm -f /etc/systemd/system/netguard-nonet.service /etc/nftables.d/netguard-nonet.nft
                sudo systemctl daemon-reload
                echo -e "${C_YELLOW}[REMOVED] Persistent 'no-net' firewall service removed.${C_RESET}"
                pause_prompt
                ;;
        esac
    done
}
# ==============================================================================
# MODULE 6: SYSTEM-WIDE /etc/hosts BLOCKLIST MANAGER
# ==============================================================================
module_hosts_manager() {
    while true; do
        clear
        echo -e "${C_BOLD}${C_CYAN}=== MODULE 6: SYSTEM-WIDE /etc/hosts BLOCKLIST MANAGER ===${C_RESET}"
        echo -e "${C_DIM}Manages DNS sinkholes cleanly inside # NETGUARD_START / # NETGUARD_END markers.${C_RESET}\n"

        local start_mark="# NETGUARD_START"
        local end_mark="# NETGUARD_END"

        echo "  1) View All Entries in /etc/hosts in New Tab ([NETGUARD] vs [MANUAL])"
        echo "  2) Block a Domain (Adds 0.0.0.0 & ::0 entries)"
        echo "  3) Unblock a NetGuard Domain"
        echo "  4) Restore Latest /etc/hosts Backup"
        echo "  0) Back"
        echo ""
        read -rp "Select option: " hopt

        case "$hopt" in
            0|"") return ;;
            1)
                ((SNAP_SEQ++))
                local ts
                ts=$(date +"%H:%M:%S")
                local snap_file="$SNAP_DIR/hosts_$(date +%Y%m%d_%H%M%S)_$$_${SNAP_SEQ}.txt"
                {
                    printf "\e[1m\e[36m=== /etc/hosts AUDIT SNAPSHOT #%d (%s) ===\e[0m\n\n" "$SNAP_SEQ" "$ts"
                    local in_ng=0
                    while IFS= read -r line; do
                        if [[ "$line" == "$start_mark" ]]; then in_ng=1; continue; fi
                        if [[ "$line" == "$end_mark" ]]; then in_ng=0; continue; fi
                        [[ -z "$line" || "$line" == \#* ]] && continue
                        if (( in_ng == 1 )); then
                            printf "  \e[36m[NETGUARD]\e[0m %s\n" "$line"
                        else
                            printf "  \e[2m[MANUAL]  \e[0m %s\n" "$line"
                        fi
                    done < /etc/hosts
                } > "$snap_file"
                open_snapshot_tab "NetGuard Hosts #${SNAP_SEQ}" "$snap_file"
                ;;
            2)
                read -rp "Enter domain to block (e.g., ://example.com): " dom
                dom="${dom,,}"
                [[ -z "$dom" || "$dom" =~ [^a-z0-9.-] ]] && { echo -e "${C_RED}Invalid domain.${C_RESET}"; pause_prompt; continue; }
                require_sudo || { pause_prompt; continue; }

                cp /etc/hosts "$BACKUP_DIR/hosts.$(date +%Y%m%d_%H%M%S).bak"

                if ! grep -qxF "$start_mark" /etc/hosts; then
                    printf "\n%s\n%s\n" "$start_mark" "$end_mark" | sudo tee -a /etc/hosts >/dev/null
                fi

                if grep -Eq "[[:space:]]${dom//./\\.}$" /etc/hosts; then
                    echo -e "${C_YELLOW}Domain '$dom' is already present in /etc/hosts.${C_RESET}"
                else
                    sudo awk -v s="$start_mark" -v d="$dom" '
                        $0 == s { print; print "0.0.0.0 " d; print "::0 " d; next }
                        { print }
                    ' /etc/hosts | sudo tee /etc/hosts.tmp >/dev/null && sudo mv /etc/hosts.tmp /etc/hosts
                    echo -e "${C_GREEN}[BLOCKED] Added 0.0.0.0 & ::0 sinkhole for '$dom' (backup saved).${C_RESET}"
                fi
                pause_prompt
                ;;
            3)
                read -rp "Enter domain to unblock: " dom
                dom="${dom,,}"
                [[ -z "$dom" ]] && continue
                require_sudo || { pause_prompt; continue; }

                cp /etc/hosts "$BACKUP_DIR/hosts.$(date +%Y%m%d_%H%M%S).bak"
                sudo awk -v s="$start_mark" -v e="$end_mark" -v d="$dom" '
                    $0 == s { in_block=1; print; next }
                    $0 == e { in_block=0; print; next }
                    in_block && ($2 == d) { next }
                    { print }
                ' /etc/hosts | sudo tee /etc/hosts.tmp >/dev/null && sudo mv /etc/hosts.tmp /etc/hosts
                echo -e "${C_GREEN}[UNBLOCKED] Removed '$dom' from NetGuard blocklist.${C_RESET}"
                pause_prompt
                ;;
            4)
                local latest
                latest=$(ls -1t "$BACKUP_DIR"/hosts.*.bak 2>/dev/null | head -n 1 || true)
                if [[ -z "$latest" ]]; then
                    echo -e "${C_YELLOW}No NetGuard backups found in $BACKUP_DIR.${C_RESET}"
                else
                    require_sudo || { pause_prompt; continue; }
                    sudo cp "$latest" /etc/hosts
                    echo -e "${C_GREEN}[RESTORED] Reverted /etc/hosts from $latest.${C_RESET}"
                fi
                pause_prompt
                ;;
        esac
    done
}

# ==============================================================================
# MAIN MENU LOOP (Mode-Separated: SIMPLE vs ADMIN)
# ==============================================================================
while true; do
    clear
    echo -e "${C_BOLD}${C_CYAN}================================================================${C_RESET}"
    echo -e "${C_BOLD}   NETGUARD v3 — Zero-Daemon Network Audit & Control (Manjaro)${C_RESET}"
    echo -e "${C_BOLD}${C_CYAN}================================================================${C_RESET}"

    if [[ "$MODE" == "ADMIN" ]]; then
        echo -e "  Mode: ${C_BOLD}${C_RED}ADMIN (Full Root Visibility)${C_RESET} | Paused: ${C_YELLOW}${#PAUSED_UNITS[@]}${C_RESET} | Frozen: ${C_YELLOW}${#STOPPED_PIDS[@]}${C_RESET} | IPs: ${C_RED}${#BLOCKED_IPS[@]}${C_RESET}"
    else
        echo -e "  Mode: ${C_BOLD}${C_GREEN}SIMPLE (User-Space / Zero-Sudo)${C_RESET} | Paused: ${C_YELLOW}${#PAUSED_UNITS[@]}${C_RESET}"
    fi
    echo -e "${C_CYAN}----------------------------------------------------------------${C_RESET}\n"

    if [[ "$MODE" == "SIMPLE" ]]; then
        echo "  1) See My Connected Apps       (Opens Full Report in New Tab)"
        echo "  2) Pause Background Downloads  (Update timers with safety tags)"
        echo "  3) Launch App Offline          (Private unshare -r -n / Flatpak)"
        echo ""
        echo -e "  ${C_YELLOW}A) Switch to ADMIN Mode        (Unlock Root Visibility + Live/System Controls)${C_RESET}"
    else
        echo "  1) See All Connections (Full)  (Root + User Report in New Tab)"
        echo "  2) Pause Background Downloads  (Update timers with safety tags)"
        echo "  3) Launch App Offline          (Private unshare -r -n / Flatpak)"
        echo -e "  ${C_RED}4) Admin Live Control          (Freeze PID / Kill / Session IP Block)${C_RESET}"
        echo -e "  ${C_RED}5) Permanent Offline Group     ('no-net' GID + KDE Menu Launcher)${C_RESET}"
        echo -e "  ${C_RED}6) System-Wide /etc/hosts      (DNS Sinkhole Blocklist Manager)${C_RESET}"
        echo ""
        echo -e "  ${C_GREEN}S) Switch to SIMPLE Mode       (Return to User-Space Mode)${C_RESET}"
    fi

    echo "  Q) Quit & Restore Session"
    echo ""
    read -rp "Choose an option: " menu_choice

    case "${menu_choice^^}" in
        1) module_connections ;;
        2) module_pause_updates ;;
        3) module_launch_offline ;;
        4) [[ "$MODE" == "ADMIN" ]] && module_admin_control ;;
        5) [[ "$MODE" == "ADMIN" ]] && module_permanent_nonet ;;
        6) [[ "$MODE" == "ADMIN" ]] && module_hosts_manager ;;
        A)
            if [[ "$MODE" == "SIMPLE" ]] && require_sudo; then
                MODE="ADMIN"
            fi
            ;;
        S)
            if [[ "$MODE" == "ADMIN" ]]; then
                MODE="SIMPLE"
            fi
            ;;
        Q|0) exit 0 ;;
    esac
done
