#!/bin/bash
#description=Keeps a VPN port forward open for a torrent container
#backgroundOnly=true

# p2p-port-forward: https://github.com/sombreserotonin/p2p-port-forward
VERSION="1.0.0"

# CONFIGURATION (each can also be set as an environment variable, e.g. CONTAINER=qbittorrent2)
CONTAINER="${CONTAINER:-qbittorrent}" # exact name of your torrent container in Unraid
LISTENING_PORT="${LISTENING_PORT:-6881}" # host port mapped to the container in the Docker tab (Proton delivers incoming traffic here)
WEBUI_PORT="${WEBUI_PORT:-8080}" # qBittorrent WebUI port inside the container, used to set its listening port
PORT_COMMAND="${PORT_COMMAND:-}" # leave empty for qBittorrent. For another torrent client: the command that sets its port (see the README)
WGTUNNEL="${WGTUNNEL:-10.2.0.1}" # WireGuard local tunnel network pool, found in Unraid's VPN Manager. Copy this address and change the final octet to 1 instead of 0.
INTERVAL="${INTERVAL:-45}" # seconds between renewals. Proton mappings only last 60s, so keep this under 60
NOTIFY_AFTER="${NOTIFY_AFTER:-10}" # send an Unraid notification once the port has been down for this many minutes (0 = never)
LOGFILE="${LOGFILE:-/var/log/natpmp_forward.log}" # /var/log will log to RAM, which is ideal. Avoid logging to the USB flash drive.
LOG_MAX_BYTES="${LOG_MAX_BYTES:-5000000}" # log is cleared once it gets bigger than this (5 MB)

# Newest Unraid release this script has been tested on. It needs Unraid 7.4 or later. It still runs on older and newer
# releases and on pre-releases (beta, rc), but shows one warning notification, because Unraid updates change Docker and
# its firewall chains, which the forwarding rules rely on.
TESTED_UNRAID="${TESTED_UNRAID:-7.4.1}"
MIN_UNRAID="7.4"

mkdir -p "$(dirname "$LOGFILE")"
log() { printf '%(%F %T)T %s\n' -1 "$1" | tee -a "$LOGFILE"; }

# Check the settings before starting
fail() { log "ERROR: $1"; exit 1; }
[[ "$CONTAINER" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail "CONTAINER '$CONTAINER' is not a valid container name."
for name in LISTENING_PORT WEBUI_PORT; do
    [[ "${!name}" =~ ^[1-9][0-9]{0,4}$ ]] && (( ${!name} <= 65535 )) || fail "$name must be a number from 1 to 65535."
done
[[ "$WGTUNNEL" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "WGTUNNEL '$WGTUNNEL' is not an IP address (for example 10.2.0.1)."
[[ "$INTERVAL" =~ ^[1-9][0-9]?$ ]] && (( INTERVAL >= 5 && INTERVAL < 60 )) || fail "INTERVAL must be from 5 to 59 seconds (Proton mappings last 60s)."
[[ "$NOTIFY_AFTER" =~ ^(0|[1-9][0-9]{0,5})$ ]] || fail "NOTIFY_AFTER must be a number of minutes, or 0 for never."
[[ "$LOG_MAX_BYTES" =~ ^[1-9][0-9]*$ ]] || fail "LOG_MAX_BYTES must be a positive number."
for name in docker iptables nsenter ip curl; do
    command -v "$name" >/dev/null || fail "This server has no '$name' command, which the script needs."
done

# Only one copy per container may run (array restarts can start a second one). The wait lets a stopped copy finish cleaning up
LOCK="/var/run/natpmp_forward_$CONTAINER.lock"
exec 9>"$LOCK"
flock -w 5 9 || { log "Another copy is already running. Exiting."; exit 0; }

# Show an Unraid notification: notify <normal|warning> <title> <text>
# In the background, because Unraid's notify waits for the email and agent scripts, and one of those can hang
notify() {
    timeout 60 /usr/local/emhttp/webGui/scripts/notify -e "p2p-port-forward" -s "p2p-port-forward: $2" -d "$3" -i "$1" &>/dev/null &
}

# Report what went wrong, and return 1. A problem is logged when it starts, not on every loop: problem <text> [details]
problem() {
    [[ "$1" == "$PROBLEM" ]] || log "$1${2:+ $2}"
    PROBLEM="$1"
    return 1
}

# Log the versions in use, and warn if this Unraid release is too old or hasn't been tested
check_versions() {
    local docker unraid title message
    # At array start, this script is started before Docker
    until docker=$(timeout 30 docker version -f '{{.Server.Version}}' 2>/dev/null); do
        problem "Docker is not running. Waiting for it to start."
        sleep 5
    done
    unraid=$(sed -n 's/^version="\(.*\)"$/\1/p' /etc/unraid-version 2>/dev/null)
    unraid="${unraid:-unknown}"
    log "Unraid $unraid, Docker $docker, $(iptables -V)"

    # sort -VC succeeds if the releases are in ascending order (7.10 is newer than 7.9)
    if ! printf '%s\n' "$MIN_UNRAID" "$unraid" | sort -VC; then
        title="unsupported Unraid release"
        message="Unraid $unraid is not supported: this script needs Unraid $MIN_UNRAID or later. Update Unraid."
    elif [[ "$unraid" == *-* ]] || ! printf '%s\n' "$unraid" "$TESTED_UNRAID" | sort -VC; then
        title="untested Unraid release"
        message="Not tested on Unraid $unraid (newest tested: $TESTED_UNRAID). Check that your torrent client is still connectable."
    else
        return
    fi
    log "WARNING: $message"
    notify warning "$title" "$message"
}

# Firewall rules added by this script carry this comment, so they can be found and removed
TAG="p2p-port-forward:$CONTAINER"

# Check (-C) or insert (-I) the rules that send LISTENING_PORT to the forwarded port: forward_rules <-C|-I>
# Proton delivers to LISTENING_PORT, Docker's own rule would send that to the container's LISTENING_PORT, and Docker drops
# traffic to ports the container doesn't publish, so both a DNAT and an ACCEPT are needed
forward_rules() {
    local proto
    for proto in tcp udp; do
        iptables -w 10 -t nat "$1" DOCKER -p "$proto" --dport "$LISTENING_PORT" -m comment --comment "$TAG" -j DNAT --to-destination "$IP:$PORT" || return
        iptables -w 10 "$1" DOCKER-USER -d "$IP" -p "$proto" --dport "$PORT" -m comment --comment "$TAG" -j ACCEPT || return
    done
}

# Remove this script's rules. Each one is deleted by its full rule, not by line number, so another copy of the script or
# Docker changing the chain at the same moment can't make it delete the wrong rule
clear_rules() {
    local table rule
    for table in nat filter; do
        # iptables -S quotes the comment; the tag has no spaces, so the quotes can go
        iptables -w 10 -t "$table" -S | tr -d '"' | grep -F -- " --comment $TAG " | while read -r _ rule; do
            # shellcheck disable=SC2086 # split the rule into its arguments
            iptables -w 10 -t "$table" -D $rule
        done
    done
}

# Ask the VPN gateway for a public port with NAT-PMP (RFC 6886), and put it in PORT: request_port <tcp|udp>
# The request is sent from inside the container's network, so it goes through the tunnel and nothing has to be installed
# in the container
request_port() {
    local operation=1 request reply
    [[ "$1" == tcp ]] && operation=2
    # Version 0, operation, two unused bytes, internal port, any public port, for 1200 seconds (Proton always gives 60)
    printf -v request '\\x%02x' 0 "$operation" 0 0 $(( LISTENING_PORT / 256 )) $(( LISTENING_PORT % 256 )) 0 0 0 0 4 176
    # Without an answer, ask again after 0.25 seconds, then wait twice as long each time, as the RFC says. dd makes sure
    # the request leaves as one packet: bash itself would split it at any byte that happens to be a newline
    read -ra reply < <(nsenter -n -t "$PID" bash -c '
        exec 3<>"/dev/udp/$0/5351"
        for wait in 0.25 0.5 1 2 4; do
            printf "%b" "$1" | dd bs=12 iflag=fullblock status=none >&3
            timeout "$wait" od -An -v -tu1 -N16 <&3 && exit
        done' "$WGTUNNEL" "$request" 2>/dev/null)
    if (( ${#reply[@]} != 16 )); then
        problem "No answer from the VPN gateway at $WGTUNNEL. Check that the tunnel is active, WGTUNNEL is correct, the server supports P2P and NAT-PMP was on when the config was made."
    elif (( reply[2] || reply[3] )); then
        problem "The VPN gateway refused to open a port (NAT-PMP result code $(( reply[2] * 256 + reply[3] ))). Check that the server supports P2P and NAT-PMP was on when the config was made."
    else
        PORT=$(( reply[10] * 256 + reply[11] ))
    fi
}

# Call qBittorrent's WebUI API from inside the container's network, where it counts as localhost: qbt <method> [curl options]
qbt() { nsenter -n -t "$PID" curl -sf -m 10 --noproxy '*' "http://127.0.0.1:$WEBUI_PORT/api/v2/$1" "${@:2}"; }

# Make qBittorrent listen on the forwarded port, and log its connection status when that changes
set_qbittorrent_port() {
    local settings current
    # The WebUI takes a few seconds to come up after the container starts, so keep trying for a bit
    settings=$(qbt app/preferences --retry 5 --retry-delay 2 --retry-max-time 20 --retry-connrefused)
    case $? in
        0) ;;
        22) problem "qBittorrent refused access to its settings. Tick 'Bypass authentication for clients on localhost' in its WebUI settings."; return ;;
        *) problem "qBittorrent's WebUI doesn't answer on port $WEBUI_PORT. Check WEBUI_PORT, and that HTTPS is off in its WebUI settings."; return ;;
    esac
    [[ "$settings" =~ \"listen_port\":([0-9]+) ]] && current="${BASH_REMATCH[1]}"
    if [[ "$current" != "$PORT" ]]; then
        qbt app/setPreferences --data-urlencode "json={\"listen_port\":$PORT}" || { problem "Could not set qBittorrent's listening port."; return; }
        log "qBittorrent's listening port changed from $current to $PORT"
    fi
    if [[ "$(qbt transfer/info)" =~ \"connection_status\":\"([a-z]+)\" && "${BASH_REMATCH[1]}" != "$STATUS" ]]; then
        STATUS="${BASH_REMATCH[1]}"
        log "qBittorrent's connection status: $STATUS"
    fi
    return 0
}

# Run PORT_COMMAND when the port changes or the container is restarted, and again if it failed
run_port_command() {
    local output="/var/run/natpmp_forward_$CONTAINER.out"
    [[ "$PID $PORT" == "$COMMAND_DONE" ]] && return
    # To a file, because $(...) would also wait for anything the command leaves running in the background
    timeout 45 bash -c "${PORT_COMMAND//%PORT%/$PORT}" &>"$output" || { problem "PORT_COMMAND failed." "$(<"$output")"; return; }
    COMMAND_DONE="$PID $PORT"
    log "PORT_COMMAND ran for port $PORT"
}

# Renew the port and put the rules and the torrent client's port in place. Returns 1 if anything went wrong
forward_port() {
    local network running tcp_port error
    # The container's process ID (0 if it isn't running) and network. Both are empty if Docker can't find it
    read -r PID network < <(timeout 30 docker container inspect -f '{{.State.Pid}} {{.HostConfig.NetworkMode}}' "$CONTAINER" 2>/dev/null)

    # The container's IP address: the one it uses towards the VPN gateway, because it can be on several networks
    IP=""
    if (( PID > 0 )) && [[ "$network" != "host" ]]; then
        [[ "$(nsenter -n -t "$PID" ip -4 route get "$WGTUNNEL" 2>/dev/null)" =~ " src "([0-9.]+) ]] && IP="${BASH_REMATCH[1]}"
    fi

    # A stopped or recreated container's old IP can go to another container, so remove the rules before anything below can
    # fail. On the first loop this removes rules left over from an earlier run
    if [[ "$IP" != "$RULES_IP" ]]; then
        clear_rules
        RULES_IP="$IP"
    fi

    if [[ -z "$PID" ]] && running=$(timeout 30 docker ps --format '{{.Names}}' 2>/dev/null); then
        problem "Container '$CONTAINER' not found. Check CONTAINER." "Running containers: ${running//$'\n'/ }"
        return
    elif [[ -z "$PID" ]]; then
        LAST_OK=$SECONDS # a stopped Docker or container is no reason for a notification
        problem "Docker is not running. Waiting for it to start."
        return
    elif (( PID == 0 )); then
        LAST_OK=$SECONDS
        problem "Container '$CONTAINER' is not running."
        return
    elif [[ -z "$IP" ]]; then
        problem "Could not find the IP address of '$CONTAINER'. Its Network Type must be a custom network such as wg0."
        return
    fi

    request_port tcp || return
    tcp_port="$PORT"
    request_port udp || return
    if (( PORT != tcp_port )); then
        problem "The VPN gave different ports for TCP and UDP, which torrent clients can't use." "(TCP $tcp_port, UDP $PORT)"
        return
    fi

    # Checked every loop, because Docker drops the rules when it restarts
    if ! forward_rules -C 2>/dev/null; then
        clear_rules
        error=$(forward_rules -I 2>&1) || { problem "Could not add the firewall rules." "$error"; return; }
        log "VPN port $PORT is open. Firewall rules set: $LISTENING_PORT to $IP:$PORT"
    fi

    if [[ -n "$PORT_COMMAND" ]]; then run_port_command; else set_qbittorrent_port; fi
}

main() {
    local start left
    # Remove the rules however this script ends. User Scripts' "Abort Script" button uses kill -9, which a trap can't catch,
    # so a separate process waits for this script's lock, which the kernel releases once the script is gone
    export -f clear_rules log
    export TAG LOGFILE
    setsid bash -c 'flock 9; clear_rules; log "Stopped. Firewall rules removed."' 9>"$LOCK" </dev/null &>/dev/null &

    PROBLEM="" RULES_IP="unknown" STATUS="" COMMAND_DONE="" NOTIFIED=0
    log "p2p-port-forward v$VERSION started for container '$CONTAINER'"
    check_versions
    LAST_OK=$SECONDS

    while true; do
        start=$SECONDS

        # Empty the log once it passes LOG_MAX_BYTES
        (( $(stat -c %s "$LOGFILE" 2>/dev/null || echo 0) > LOG_MAX_BYTES )) && : > "$LOGFILE"

        if forward_port; then
            if [[ -n "$PROBLEM" ]]; then
                log "Port forwarding is working."
                (( NOTIFIED )) && notify normal "port forwarding is working again" "VPN port $PORT is forwarded to '$CONTAINER'."
            fi
            PROBLEM="" NOTIFIED=0 LAST_OK=$SECONDS
            # INTERVAL counts from the start of the loop, so a slow WebUI can't make the next renewal too late. The limits
            # are for when the server's clock is set in the meantime, which changes SECONDS too
            left=$(( start + INTERVAL - SECONDS ))
            sleep $(( left < 0 ? 0 : left > INTERVAL ? INTERVAL : left ))
        else
            if (( NOTIFY_AFTER && ! NOTIFIED && SECONDS - LAST_OK >= NOTIFY_AFTER * 60 )); then
                notify warning "port forwarding is down" "$PROBLEM"
                NOTIFIED=1
            fi
            sleep 5 # short, so the mapping can still be renewed before it expires
        fi
    done
}

# The lock is hidden from everything main starts (9>&-), so a leftover sleep or docker command never holds it
main 9>&-
