#!/bin/bash
# End-to-end test: runs the script against real Docker and a real qBittorrent, with a stand-in for Proton's gateway, and
# checks that connections from the internet arrive. It needs root, Docker and Python, takes about half a minute, and
# removes everything it made: sudo bash tests/e2e.sh
cd "$(dirname "$0")/.." || exit 1

IMAGE="${IMAGE:-ghcr.io/linuxserver/qbittorrent:5.3.1_v2.1.3-ls491}" # the tested version in the README
NAME="p2p-e2e" # of the container, its Docker network, the tunnel and the network namespace at its other end
TMP=$(mktemp -d)
export CONTAINER="$NAME" LISTENING_PORT=16881 WGTUNNEL=203.0.113.1 INTERVAL=5 LOGFILE="$TMP/log"

cleanup() {
    kill -9 "$script" "$gateway"
    docker rm -f "$NAME"
    docker network rm "$NAME"
    ip link del "$NAME"
    ip netns del "$NAME"
    rm -rf "$TMP" "/var/run/natpmp_forward_$NAME".*
}
trap 'cleanup &>/dev/null' EXIT

# Wait up to a minute until a command succeeds: check <description> <command> [arguments]
check() {
    local end=$(( SECONDS + 60 ))
    until "${@:2}" &>/dev/null; do
        if (( SECONDS > end )); then
            printf 'FAIL  %s\n\nThe log of the script:\n' "$1"
            cat "$LOGFILE"
            exit 1
        fi
        sleep 0.5
    done
    echo "ok    $1"
}

# Connect like a peer on the internet, over TCP and UDP (a DHT ping). Proton delivers both to LISTENING_PORT on the
# tunnel address, whatever the public port is
reachable() {
    ip netns exec "$NAME" python3 - <<'EOF'
import socket
address = ("203.0.113.2", 16881)
socket.create_connection(address, 2).close()
udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
udp.settimeout(2)
udp.sendto(b"d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe", address)
assert b"1:y1:r" in udp.recv(1500)
EOF
}
listens_on() {
    docker exec "$NAME" curl -sf http://127.0.0.1:8080/api/v2/app/preferences | grep -q "\"listen_port\":$1,"
}
rules() { [[ $( (iptables -t nat -S; iptables -S) | grep -c "p2p-port-forward:$NAME") == "$1" ]]; }
vpn_gives() { echo "$1" > "$TMP/new" && mv "$TMP/new" "$TMP/port"; }

# The tunnel: this server is 203.0.113.2, and a network namespace plays Proton at 203.0.113.1
ip netns add "$NAME"
ip link add "$NAME" type veth peer name eth0 netns "$NAME"
ip addr add 203.0.113.2/24 dev "$NAME"
ip link set "$NAME" up
ip -n "$NAME" addr add 203.0.113.1/24 dev eth0
ip -n "$NAME" link set eth0 up

# Proton's NAT-PMP gateway (RFC 6886): gives the port in $TMP/port for 60 seconds
vpn_gives 40001
ip netns exec "$NAME" python3 - "$TMP/port" <<'EOF' &
import socket, struct, sys
gateway = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
gateway.bind(("203.0.113.1", 5351))
while True:
    request, sender = gateway.recvfrom(64)
    version, operation, _, private_port, _, _ = struct.unpack("!BBHHHI", request)
    assert (version, private_port) == (0, 16881), request
    public_port = int(open(sys.argv[1]).read())
    gateway.sendto(struct.pack("!BBHIHHI", 0, 128 + operation, 0, 0, private_port, public_port, 60), sender)
EOF
gateway=$!

# qBittorrent, set up as the README says. The tunnel's DNS doesn't answer here, so it stays off the public DHT network
mkdir -p "$TMP/config/qBittorrent"
printf '[LegalNotice]\nAccepted=true\n\n[Preferences]\nWebUI\\LocalHostAuth=false\n' \
    > "$TMP/config/qBittorrent/qBittorrent.conf"
docker network create --subnet 198.51.100.0/24 "$NAME" >/dev/null
docker run -d --quiet --name "$NAME" --network "$NAME" --dns 203.0.113.1 -p 16881:16881 -p 16881:16881/udp \
    -v "$TMP/config:/config" "$IMAGE" >/dev/null || exit 1

bash p2p-port-forward-script.sh >/dev/null &
script=$!
check "qBittorrent gets the forwarded port" listens_on 40001
check "connections from the internet arrive" reachable

vpn_gives 40002
check "qBittorrent follows when the VPN gives another port" listens_on 40002
check "connections arrive on the new port" reachable
check "the old port's firewall rules are gone" rules 4

docker stop "$NAME" >/dev/null
check "the firewall rules go when the container stops" rules 0
docker start "$NAME" >/dev/null
check "connections arrive again when it's back" reachable

kill -9 "$script" # what User Scripts' Abort Script does
wait "$script" 2>/dev/null
check "the firewall rules go when the script is aborted" rules 0

PORT_COMMAND="echo %PORT% > $TMP/command" bash p2p-port-forward-script.sh >/dev/null &
script=$!
check "PORT_COMMAND gets the port" grep -qx 40002 "$TMP/command"
echo "All passed"
