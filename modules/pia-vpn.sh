# Keeps a PIA WireGuard tunnel up inside the network namespace $PIA_NETNS and,
# when $PIA_PORT_FORWARD is 1, keeps a forwarded port bound on it.
#
# Environment:
#   PIA_USER, PIA_PASS  account credentials
#   PIA_CA_CERT         PIA's CA certificate (ca.rsa.4096.crt)
#   PIA_NETNS           network namespace holding the tunnel
#   PIA_INTERFACE       name of the WireGuard interface
#   PIA_REGIONS         space-separated region ids in order of preference
#   PIA_MAX_LATENCY     connect timeout in seconds when probing for the fastest region
#   PIA_PORT_FORWARD    1 to request a forwarded port, 0 otherwise
#   PIA_PORT_HOOK       executable run inside the namespace with $port set, or empty

serverlist_url='https://serverlist.piaservers.net/vpninfo/servers/v6'
token_url='https://www.privateinternetaccess.com/api/client/v2/token'

handshake_timeout=240
bind_interval=900
min_delay=5
max_delay=300
healthy_after=600

log() {
  echo "$*" >&2
}

die() {
  log "$*"
  exit 1
}

in_ns() {
  ip netns exec "$PIA_NETNS" "$@"
}

field() {
  jq -r --arg name "$1" '.[$name] // empty' <<<"$2" 2>/dev/null || true
}

# Prints "<connect time> <region id>" for each region in the JSON array $1
# that is hosted in the country it is named after and whose meta server
# answers within $PIA_MAX_LATENCY.
probe_regions() {
  local id ip latency
  while read -r id ip; do
    {
      latency=$(curl -so /dev/null --connect-timeout "$PIA_MAX_LATENCY" \
        -w '%{time_connect}' "http://$ip:443") && echo "$latency $id"
    } &
  done < <(jq -r '.[] | select(.geo | not) | "\(.id) \(.servers.meta[0].ip)"' <<<"$1")
  wait
}

# Sets region_id, wg_ip and wg_cn to the first preferred region that has a
# WireGuard server, or to the fastest such region when none of them has one.
select_region() {
  local list candidates preferred id region=''

  list=$(curl -sS -m 10 --retry 2 "$serverlist_url")
  # The list is one line of JSON followed by a signature.
  candidates=$(jq -c --argjson pf "$PIA_PORT_FORWARD" \
    '[.regions[] | select((.servers.wg | length) > 0 and ($pf == 0 or .port_forward))]' \
    <<<"${list%%$'\n'*}")

  read -ra preferred <<<"$PIA_REGIONS"
  for id in "${preferred[@]}"; do
    region=$(jq -c --arg id "$id" '.[] | select(.id == $id)' <<<"$candidates")
    if [[ -n $region ]]; then
      break
    fi
    log "Region $id offers no usable WireGuard server."
  done

  if [[ -z $region ]]; then
    log "Probing for the fastest region."
    id=$(probe_regions "$candidates" | sort -n | awk 'NR == 1 { print $2 }')
    [[ -n $id ]] || die "No region answered within ${PIA_MAX_LATENCY}s."
    region=$(jq -c --arg id "$id" '.[] | select(.id == $id)' <<<"$candidates")
  fi

  region_id=$(field id "$region")
  wg_ip=$(jq -r '.servers.wg[0].ip' <<<"$region")
  wg_cn=$(jq -r '.servers.wg[0].cn' <<<"$region")
}

fetch_token() {
  local response
  response=$(printf %s "$PIA_PASS" | curl -sS -m 10 \
    --form-string "username=$PIA_USER" --form 'password=<-' "$token_url")
  token=$(field token "$response")
  [[ -n $token ]] || die "PIA issued no token: $response"
}

# Registers a new key pair with the selected server and sets private_key,
# server_key, server_port, peer_ip and gateway.
register_key() {
  local public_key response
  private_key=$(wg genkey)
  public_key=$(wg pubkey <<<"$private_key")
  response=$(printf %s "$token" | curl -sS -m 10 -G \
    --connect-to "$wg_cn::$wg_ip:" --cacert "$PIA_CA_CERT" \
    --data-urlencode 'pt@-' --data-urlencode "pubkey=$public_key" \
    "https://$wg_cn:1337/addKey")
  [[ $(field status "$response") == OK ]] || die "$wg_cn rejected the WireGuard key: $response"
  server_key=$(field server_key "$response")
  server_port=$(field server_port "$response")
  peer_ip=$(field peer_ip "$response")
  gateway=$(field server_vip "$response")
}

# Replaces the interface in the namespace with one configured for the
# registered key and routes all of the namespace's traffic through it.
configure_interface() {
  ip link delete "$PIA_INTERFACE" 2>/dev/null || true
  ip -n "$PIA_NETNS" link delete "$PIA_INTERFACE" 2>/dev/null || true

  # A WireGuard interface keeps sending its encrypted packets from the
  # namespace it was created in: https://www.wireguard.com/netns/
  ip link add "$PIA_INTERFACE" type wireguard
  ip link set "$PIA_INTERFACE" netns "$PIA_NETNS"

  in_ns wg setconf "$PIA_INTERFACE" /dev/stdin <<EOF
[Interface]
PrivateKey = $private_key

[Peer]
PublicKey = $server_key
Endpoint = $wg_ip:$server_port
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

  ip -n "$PIA_NETNS" address add "$peer_ip/32" dev "$PIA_INTERFACE"
  ip -n "$PIA_NETNS" link set "$PIA_INTERFACE" up
  ip -n "$PIA_NETNS" route add default dev "$PIA_INTERFACE"
}

# Succeeds while the last WireGuard handshake is younger than $handshake_timeout.
tunnel_alive() {
  local latest
  latest=$(in_ns wg show "$PIA_INTERFACE" latest-handshakes | cut -f2)
  ((EPOCHSECONDS - ${latest:-0} < handshake_timeout))
}

# Calls endpoint $1 of the port forwarding API on the tunnel's gateway with
# the remaining arguments passed to curl.
gateway_api() {
  local endpoint=$1
  shift
  in_ns curl -sS -m 10 --retry 2 -G \
    --connect-to "$wg_cn::$gateway:" --cacert "$PIA_CA_CERT" \
    "$@" "https://$wg_cn:19999/$endpoint"
}

# Requests a forwarded port and sets payload, signature, port and next_bind.
request_port() {
  local response
  response=$(printf %s "$token" | gateway_api getSignature --data-urlencode 'token@-')
  [[ $(field status "$response") == OK ]] || die "$wg_cn issued no port forwarding signature: $response"
  payload=$(field payload "$response")
  signature=$(field signature "$response")
  port=$(base64 -d <<<"$payload" | jq -r '.port')
  next_bind=0
  log "Forwarding port $port."
}

# Rebinds the forwarded port and runs the port hook once $next_bind has passed.
refresh_port() {
  ((SECONDS >= next_bind)) || return 0

  local response
  response=$(gateway_api bindPort \
    --data-urlencode "payload=$payload" --data-urlencode "signature=$signature")
  [[ $(field status "$response") == OK ]] || die "$wg_cn refused to bind port $port: $response"

  if [[ -z $PIA_PORT_HOOK ]] || in_ns env "port=$port" "$PIA_PORT_HOOK"; then
    next_bind=$((SECONDS + bind_interval))
  else
    log "Port hook failed for port $port; retrying in 30s."
    next_bind=$((SECONDS + 30))
  fi
}

# Connects and then blocks for as long as the tunnel stays usable. Exits
# non-zero once it is not.
session() {
  select_region
  fetch_token
  register_key
  configure_interface

  local deadline=$((SECONDS + 15))
  until tunnel_alive; do
    ((SECONDS < deadline)) || die "No WireGuard handshake with $wg_cn ($region_id)."
    sleep 1
  done
  log "Connected to $region_id ($wg_cn) as $peer_ip."

  if [[ $PIA_PORT_FORWARD == 1 ]]; then
    request_port
  fi

  while tunnel_alive; do
    if [[ $PIA_PORT_FORWARD == 1 ]]; then
      refresh_port
    fi
    sleep 30
  done
  die "Lost the WireGuard handshake with $wg_cn ($region_id)."
}

delay=$min_delay
while true; do
  started=$SECONDS

  # Bash ignores errexit in a function called from a condition or an && / ||
  # list, so the session runs as a plain command in a subshell.
  set +e
  (
    set -e
    session
  )
  set -e

  if ((SECONDS - started >= healthy_after)); then
    delay=$min_delay
  fi
  log "Reconnecting in ${delay}s."
  sleep "$delay"
  delay=$((delay * 2 < max_delay ? delay * 2 : max_delay))
done
