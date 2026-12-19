#!/bin/bash
#
# WireGuard Road Warrior Installer — Bastion Edition
# Inspired by https://github.com/Nyr/openvpn-install
#
# Features:
#   - All parameters configurable at install with sensible defaults
#   - Clients can reach ALL subnets the server is connected to (auto-detected)
#   - Stateful iptables rules (conntrack) — hardens against unsolicited inbound
#   - Per-source rate limit on new WireGuard flows to mitigate DoS
#   - Add / revoke clients live (no restart)
#   - QR code output for mobile clients
#   - Startup check against the Ubuntu apt repositories for a newer WireGuard
#
# Supported: Ubuntu 22.04+ only

if readlink /proc/$$/exe | grep -q "dash"; then
	echo 'This installer needs to be run with "bash", not "sh".'
	exit
fi

# Discard any input typed before the first prompt
read -N 999999 -t 0.001

# ── OS detection ──────────────────────────────────────────────────────────────

if ! grep -qs '^ID=ubuntu' /etc/os-release; then
	echo "Unsupported distribution. This installer supports Ubuntu 22.04 or later only."
	exit
fi

os_version=$(grep 'VERSION_ID' /etc/os-release | cut -d '"' -f 2 | tr -d '.')
if [[ "$os_version" -lt 2204 ]]; then
	echo "Ubuntu 22.04 or later is required to use this installer."
	exit
fi

if [[ "$EUID" -ne 0 ]]; then
	echo "This installer needs to be run with superuser privileges."
	exit
fi

WG_DIR="/etc/wireguard"
WG_CONF="$WG_DIR/wg0.conf"
CLIENTS_DIR="$WG_DIR/clients"
CLIENTS_FILE="$WG_DIR/clients.txt"
PARAMS_FILE="$WG_DIR/params"

# ── Helpers ───────────────────────────────────────────────────────────────────

# Returns a ", "-separated list of all subnets directly reachable via any NIC,
# excluding loopback, link-local and the VPN subnet. Lets clients reach every
# network the server is connected to without naming specific interfaces.
get_local_subnets() {
	source "$PARAMS_FILE"
	ip -o -4 route show scope link \
		| awk '{print $1}' \
		| grep -v '^127\.' \
		| grep -v '^169\.254\.' \
		| grep -v "^${VPN_NET_BASE//./\\.}\." \
		| sort -u \
		| paste -sd ',' \
		| sed 's/,/, /g'
}

build_client_allowed_ips() {
	source "$PARAMS_FILE"
	local subnets
	subnets=$(get_local_subnets)
	if [[ -n "$subnets" ]]; then
		echo "$VPN_SUBNET, $subnets"
	else
		echo "$VPN_SUBNET"
	fi
}

# Prints the lowest free client IP (.2–.254) not used in wg0.conf.
# Reuses addresses of revoked clients; fails when the range is exhausted.
next_client_ip() {
	source "$PARAMS_FILE"
	local used octet
	used=$(grep -oE "^AllowedIPs = ${VPN_NET_BASE//./\\.}\.[0-9]+/32" "$WG_CONF" 2>/dev/null \
		| grep -oE '[0-9]+/32$' | cut -d/ -f1)
	for octet in {2..254}; do
		if ! grep -qx "$octet" <<< "$used"; then
			echo "$VPN_NET_BASE.$octet"
			return 0
		fi
	done
	return 1
}

# Append a [Peer] block to wg0.conf
write_peer_to_conf() {
	local name="$1" pub="$2" psk="$3" ip="$4"
	printf '\n[Peer]\n# %s\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s/32\n' \
		"$name" "$pub" "$psk" "$ip" >> "$WG_CONF"
}

# Remove the [Peer] block containing the given public key from wg0.conf
remove_peer_from_conf() {
	local pub="$1"
	# An empty key would match every peer — never allow it
	[[ -z "$pub" ]] && return 1
	awk -v pub="$pub" '
		/^\[Peer\]/ {
			if (buf != "" && !skip) printf "%s", buf
			buf = $0 "\n"; skip = 0; next
		}
		buf != "" {
			if (index($0, pub)) skip = 1
			buf = buf $0 "\n"; next
		}
		{ print }
		END { if (buf != "" && !skip) printf "%s", buf }
	' "$WG_CONF" > "${WG_CONF}.tmp" && chmod 600 "${WG_CONF}.tmp" && mv "${WG_CONF}.tmp" "$WG_CONF"
}

# Write the .conf file for a client, pulling all settings from $PARAMS_FILE
write_client_conf() {
	local name="$1" client_ip="$2" client_priv="$3" psk="$4"
	source "$PARAMS_FILE"
	local allowed_ips
	allowed_ips=$(build_client_allowed_ips)
	mkdir -p "$CLIENTS_DIR"
	chmod 700 "$CLIENTS_DIR"
	cat > "$CLIENTS_DIR/$name.conf" << EOF
[Interface]
Address = $client_ip/32
PrivateKey = $client_priv
DNS = $CLIENT_DNS
MTU = $MTU

[Peer]
# Server
PublicKey = $SERVER_PUB
PresharedKey = $psk
Endpoint = $SERVER_ENDPOINT:$SERVER_PORT
AllowedIPs = $allowed_ips
PersistentKeepalive = $KEEPALIVE
EOF
	chmod 600 "$CLIENTS_DIR/$name.conf"
}

show_qr() {
	local name="$1"
	if [[ ! -f "$CLIENTS_DIR/$name.conf" ]]; then
		echo
		echo "Config file for $name not found: $CLIENTS_DIR/$name.conf"
		return
	fi
	echo
	if hash qrencode 2>/dev/null; then
		echo "QR code for $name (scan with WireGuard mobile app):"
		qrencode -t ansiutf8 < "$CLIENTS_DIR/$name.conf"
	else
		echo "(Install qrencode to show a QR code)"
	fi
	echo "Config file: $CLIENTS_DIR/$name.conf"
}

sanitize_name() {
	sed 's/[^0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-]/_/g' <<< "$1"
}

# Prompt for a client from $CLIENTS_FILE; sets $client and $client_pub.
# Exits when there are no clients.
select_client() {
	local prompt="$1" count number
	count=$(grep -c '' "$CLIENTS_FILE" 2>/dev/null)
	if [[ "${count:-0}" -eq 0 ]]; then
		echo
		echo "There are no existing clients!"
		exit
	fi
	echo
	echo "$prompt"
	awk '{print NR") "$1"  ("$3")"}' "$CLIENTS_FILE"
	read -p "Client: " number
	until [[ "$number" =~ ^[0-9]+$ && "$number" -ge 1 && "$number" -le "$count" ]]; do
		echo "$number: invalid selection."
		read -p "Client: " number
	done
	client=$(awk -v n="$number" 'NR == n {print $1}' "$CLIENTS_FILE")
	client_pub=$(awk -v n="$number" 'NR == n {print $2}' "$CLIENTS_FILE")
}

# Valid VPN subnet: a.b.c.0/16–24, octets ≤ 255, and its base not already
# used by an address on this server.
valid_vpn_subnet() {
	local subnet="$1" ip prefix octet
	[[ "$subnet" =~ ^([0-9]{1,3}\.){3}0/[0-9]{1,2}$ ]] || return 1
	ip="${subnet%/*}"
	prefix="${subnet#*/}"
	(( 10#$prefix >= 16 && 10#$prefix <= 24 )) || return 1
	for octet in ${ip//./ }; do
		(( 10#$octet <= 255 )) || return 1
	done
	! ip -o -4 addr | awk '{print $4}' | grep -q "^${ip%.*}\."
}

# Comma-separated list of IPv4 addresses
valid_dns_list() {
	[[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(,([0-9]{1,3}\.){3}[0-9]{1,3})*$ ]]
}

get_wireguard_version() {
	local wg_version package_version

	if command -v wg >/dev/null 2>&1; then
		wg_version=$(wg --version 2>/dev/null | head -n1)
	fi

	package_version=$(get_wireguard_package_version)

	if [[ -n "$wg_version" && -n "$package_version" ]]; then
		echo "$wg_version (package: $package_version)"
	elif [[ -n "$wg_version" ]]; then
		echo "$wg_version"
	elif [[ -n "$package_version" ]]; then
		echo "wireguard-tools package $package_version"
	else
		echo "unknown"
	fi
}

# Installed wireguard-tools package version (empty if not installed)
get_wireguard_package_version() {
	dpkg-query -W -f='${Status} ${Version}\n' wireguard-tools 2>/dev/null \
		| awk '$3 == "installed" {print $4}'
}

# All wireguard-tools versions offered by the configured apt repositories, newest first
# (package lists were already refreshed by the startup update check)
list_wireguard_versions() {
	apt-cache madison wireguard-tools 2>/dev/null \
		| awk -F'|' '{gsub(/^[ \t]+|[ \t]+$/, "", $2); if ($2 != "" && !seen[$2]++) print $2}'
}

install_wireguard_version() {
	local version="$1"
	apt-get install -y --allow-downgrades wireguard-tools="$version"
}

# Runs on every launch: refresh apt, compare the installed wireguard-tools with
# the candidate from the Ubuntu repositories and report if an update exists.
# Informational only — updating is done from the "Update WireGuard" menu option.
check_wireguard_update() {
	local installed candidate

	# Nothing to compare against on a fresh install
	installed=$(get_wireguard_package_version)
	[[ -z "$installed" ]] && return

	echo "Checking the Ubuntu repositories for WireGuard updates..."
	if ! apt-get update -qq >/dev/null 2>&1; then
		echo "Could not refresh the apt package lists; skipping update check."
		echo
		return
	fi

	candidate=$(apt-cache policy wireguard-tools 2>/dev/null | awk '/Candidate:/ {print $2}')
	if [[ -z "$candidate" || "$candidate" = "(none)" ]] \
		|| ! dpkg --compare-versions "$installed" lt "$candidate"; then
		echo "WireGuard ($installed) is up to date."
		echo
		return
	fi

	echo
	echo "*** A newer WireGuard version is available from the Ubuntu repositories ***"
	echo "  Installed : $installed"
	echo "  Available : $candidate"
	echo "  To update : choose \"Update WireGuard\" in the menu below"
	echo
}

update_wireguard() {
	local current_version selected_version version version_number
	local versions=()

	current_version=$(get_wireguard_package_version)
	echo
	echo "Current installed version: $(get_wireguard_version)"
	echo
	echo "Checking available WireGuard versions..."

	mapfile -t versions < <(list_wireguard_versions)

	if [[ "${#versions[@]}" -eq 0 ]]; then
		echo
		echo "No installable WireGuard versions were found in the configured package repositories."
		return
	fi

	echo
	echo "Available versions:"
	version_number=1
	for version in "${versions[@]}"; do
		if [[ "$version" = "$current_version" ]]; then
			echo "   $version_number) $version (installed)"
		else
			echo "   $version_number) $version"
		fi
		version_number=$((version_number + 1))
	done
	echo "   0) Cancel"

	read -p "Version: " version_number
	until [[ "$version_number" =~ ^[0-9]+$ && "$version_number" -ge 0 && "$version_number" -le "${#versions[@]}" ]]; do
		echo "$version_number: invalid selection."
		read -p "Version: " version_number
	done

	if [[ "$version_number" -eq 0 ]]; then
		echo
		echo "Update aborted!"
		return
	fi

	selected_version="${versions[$((version_number - 1))]}"
	if [[ "$selected_version" = "$current_version" ]]; then
		echo
		echo "Version $selected_version is already installed."
		return
	fi

	echo
	echo "Updating WireGuard to version $selected_version..."
	if install_wireguard_version "$selected_version"; then
		echo
		echo "WireGuard update finished."
	else
		echo
		echo "WireGuard update failed."
	fi
	echo "Installed version: $(get_wireguard_version)"
}

# ── Startup: update check is the first thing shown ───────────────────────────

clear
check_wireguard_update

# ── Fresh Install ─────────────────────────────────────────────────────────────

if [[ ! -e "$WG_CONF" ]]; then
	echo 'Welcome to the WireGuard road warrior installer!'
	echo

	# ── Select bind IP ────────────────────────────────────────────────────────
	mapfile -t local_ips < <(ip -4 addr | grep inet | grep -vE '127(\.[0-9]{1,3}){3}' \
		| cut -d '/' -f 1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}')
	if [[ "${#local_ips[@]}" -eq 0 ]]; then
		echo "No IPv4 address found on this server."
		exit 1
	elif [[ "${#local_ips[@]}" -eq 1 ]]; then
		bind_ip="${local_ips[0]}"
	else
		echo "Which IPv4 address should WireGuard bind to?"
		printf '%s\n' "${local_ips[@]}" | nl -s ') '
		read -p "IPv4 address [1]: " ip_number
		until [[ -z "$ip_number" || "$ip_number" =~ ^[0-9]+$ && "$ip_number" -ge 1 && "$ip_number" -le "${#local_ips[@]}" ]]; do
			echo "$ip_number: invalid selection."
			read -p "IPv4 address [1]: " ip_number
		done
		[[ -z "$ip_number" ]] && ip_number="1"
		bind_ip="${local_ips[$((ip_number - 1))]}"
	fi

	# If behind NAT (RFC 1918 or CGNAT 100.64.0.0/10), ask for the public endpoint
	if grep -qE '^(10\.|172\.1[6789]\.|172\.2[0-9]\.|172\.3[01]\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)' <<< "$bind_ip"; then
		echo
		echo "This server is behind NAT. What is the public IPv4 address or hostname?"
		get_public_ip=$(grep -m 1 -oE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' <<< \
			"$(wget -T 10 -t 1 -4qO- "http://ip1.dynupdate.no-ip.com/" \
			|| curl -m 10 -4Ls "http://ip1.dynupdate.no-ip.com/")")
		read -p "Public IPv4 address / hostname [$get_public_ip]: " public_ip
		until [[ -n "$get_public_ip" || -n "$public_ip" ]]; do
			echo "Invalid input."
			read -p "Public IPv4 address / hostname: " public_ip
		done
		[[ -z "$public_ip" ]] && public_ip="$get_public_ip"
		endpoint="$public_ip"
	else
		endpoint="$bind_ip"
	fi

	# ── Parameters ────────────────────────────────────────────────────────────
	echo
	echo "WireGuard listen port:"
	read -p "Port [51820]: " port
	until [[ -z "$port" || "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]]; do
		echo "$port: invalid port."
		read -p "Port [51820]: " port
	done
	[[ -z "$port" ]] && port="51820"

	echo
	echo "VPN subnet (/16 to /24, must not overlap any existing NIC subnet):"
	read -p "Subnet [10.112.0.0/24]: " vpn_subnet
	[[ -z "$vpn_subnet" ]] && vpn_subnet="10.112.0.0/24"
	until valid_vpn_subnet "$vpn_subnet"; do
		echo "$vpn_subnet: invalid or already in use — use an unused range like 10.112.0.0/24"
		read -p "Subnet [10.112.0.0/24]: " vpn_subnet
		[[ -z "$vpn_subnet" ]] && vpn_subnet="10.112.0.0/24"
	done

	# Derive server IP (last octet → 1) and prefix base (e.g., 10.112.0)
	vpn_net_base="${vpn_subnet%.*}"
	vpn_server_ip="${vpn_net_base}.1"
	vpn_prefix="${vpn_subnet#*/}"

	echo
	echo "DNS server(s) pushed to clients (comma-separated IPs):"
	read -p "DNS [1.1.1.1]: " client_dns
	client_dns="${client_dns// /}"
	until [[ -z "$client_dns" ]] || valid_dns_list "$client_dns"; do
		echo "$client_dns: invalid — use IPv4 addresses like 1.1.1.1,8.8.8.8"
		read -p "DNS [1.1.1.1]: " client_dns
		client_dns="${client_dns// /}"
	done
	[[ -z "$client_dns" ]] && client_dns="1.1.1.1"

	echo
	echo "Interface MTU (1420 works for most; lower if clients report fragmentation):"
	read -p "MTU [1420]: " mtu
	until [[ -z "$mtu" || "$mtu" =~ ^[0-9]+$ && "$mtu" -ge 576 && "$mtu" -le 9000 ]]; do
		echo "$mtu: invalid MTU."
		read -p "MTU [1420]: " mtu
	done
	[[ -z "$mtu" ]] && mtu="1420"

	echo
	echo "PersistentKeepalive for clients (seconds; 0 disables; keeps NAT mappings alive):"
	read -p "Keepalive [25]: " keepalive
	until [[ -z "$keepalive" || "$keepalive" =~ ^[0-9]+$ && "$keepalive" -le 65535 ]]; do
		echo "$keepalive: invalid."
		read -p "Keepalive [25]: " keepalive
	done
	[[ -z "$keepalive" ]] && keepalive="25"

	echo
	echo "Allow VPN clients to communicate with each other?"
	read -p "Client-to-client [yes]: " c2c
	[[ -z "$c2c" ]] && c2c="yes"
	[[ "$c2c" =~ ^[yY] ]] && client_to_client="yes" || client_to_client="no"

	echo
	echo "Name for the first client:"
	read -p "Name [client]: " unsanitized_client
	first_client=$(sanitize_name "$unsanitized_client")
	[[ -z "$first_client" ]] && first_client="client"

	# ── Install ───────────────────────────────────────────────────────────────
	echo
	echo "WireGuard installation is ready to begin."
	echo "  Endpoint  : $endpoint:$port"
	echo "  VPN subnet: $vpn_subnet (server: $vpn_server_ip)"
	echo "  DNS       : $client_dns"
	echo "  MTU       : $mtu"
	echo "  Keepalive : ${keepalive}s"
	echo "  C2C       : $client_to_client"
	echo "  1st client: $first_client"
	echo
	read -n1 -r -p "Press any key to continue..."
	echo

	apt-get update
	if ! apt-get install -y wireguard qrencode iptables; then
		echo
		echo "Package installation failed. Fix the apt error above and run the installer again."
		exit 1
	fi

	# IP forwarding
	echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-wireguard-forward.conf
	echo 1 > /proc/sys/net/ipv4/ip_forward

	# Server keys (umask keeps any key material written below private)
	umask 077
	server_priv=$(wg genkey)
	server_pub=$(echo "$server_priv" | wg pubkey)

	# Persist all params — used by client-add, helper functions, etc.
	# Values are shell-quoted so the file can be sourced safely.
	mkdir -p "$WG_DIR"
	{
		printf 'SERVER_PUB=%q\n' "$server_pub"
		printf 'SERVER_PORT=%q\n' "$port"
		printf 'SERVER_ENDPOINT=%q\n' "$endpoint"
		printf 'VPN_SUBNET=%q\n' "$vpn_subnet"
		printf 'VPN_NET_BASE=%q\n' "$vpn_net_base"
		printf 'VPN_PREFIX=%q\n' "$vpn_prefix"
		printf 'CLIENT_DNS=%q\n' "$client_dns"
		printf 'MTU=%q\n' "$mtu"
		printf 'KEEPALIVE=%q\n' "$keepalive"
		printf 'CLIENT_TO_CLIENT=%q\n' "$client_to_client"
	} > "$PARAMS_FILE"
	chmod 600 "$PARAMS_FILE"

	# ── NAT / firewall scripts ────────────────────────────────────────────────
	# Security model:
	#   - MASQUERADE for traffic leaving any NIC other than wg0 → clients reach
	#     all server-connected subnets; client-to-client keeps real source IPs
	#   - Stateful FORWARD: NEW+ESTABLISHED from wg0; ESTABLISHED only back to wg0
	#     (prevents unsolicited inbound through the FORWARD chain)
	#   - Per-source rate limit on new WireGuard flows; excess is dropped
	#   - Full INPUT ACCEPT from wg0 — bastion design: all server services accessible
	#
	# Rules are inserted at explicit positions so they land at the top of each
	# chain in exactly the order listed.

	if [[ "$client_to_client" = "no" ]]; then
		c2c_add="\$IPT -I FORWARD 1 -i \$WG_FACE -o \$WG_FACE -j DROP"
		c2c_del="\$IPT -D FORWARD -i \$WG_FACE -o \$WG_FACE -j DROP"
	else
		c2c_add="# client-to-client traffic: allowed"
		c2c_del="# client-to-client traffic: allowed"
	fi

	cat > "$WG_DIR/add-nat.sh" << EOF
#!/bin/bash
## /etc/wireguard/add-nat.sh — generated by wg-install.sh
IPT="/usr/sbin/iptables"
WG_FACE="wg0"
SUB_NET="$vpn_subnet"
WG_PORT="$port"
RATE="--hashlimit-upto 60/min --hashlimit-burst 20 --hashlimit-mode srcip --hashlimit-name wg_handshake"

## NAT: masquerade VPN traffic leaving any other NIC (reaches all server-connected subnets)
\$IPT -t nat -I POSTROUTING 1 -s \$SUB_NET ! -o \$WG_FACE -j MASQUERADE

## INPUT 1: allow all traffic from VPN interface (bastion — all server ports open to clients)
\$IPT -I INPUT 1 -i \$WG_FACE -j ACCEPT
## INPUT 2-3: new WireGuard flows — accept up to 60/min (burst 20) per source IP, drop the rest
\$IPT -I INPUT 2 -p udp --dport \$WG_PORT -m conntrack --ctstate NEW -m hashlimit \$RATE -j ACCEPT
\$IPT -I INPUT 3 -p udp --dport \$WG_PORT -m conntrack --ctstate NEW -j DROP
## INPUT 4: established WireGuard traffic (needed when the INPUT policy is DROP, e.g. ufw)
\$IPT -I INPUT 4 -p udp --dport \$WG_PORT -j ACCEPT

## FORWARD 1: stateful — new+established connections FROM VPN clients
\$IPT -I FORWARD 1 -i \$WG_FACE -m conntrack --ctstate NEW,RELATED,ESTABLISHED -j ACCEPT
## FORWARD 2: stateful — only established/related return traffic BACK to VPN clients
\$IPT -I FORWARD 2 -o \$WG_FACE -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

## Client-to-client (inserted above the FORWARD rules when disabled)
$c2c_add
EOF

	cat > "$WG_DIR/del-nat.sh" << EOF
#!/bin/bash
## /etc/wireguard/del-nat.sh — generated by wg-install.sh
IPT="/usr/sbin/iptables"
WG_FACE="wg0"
SUB_NET="$vpn_subnet"
WG_PORT="$port"
RATE="--hashlimit-upto 60/min --hashlimit-burst 20 --hashlimit-mode srcip --hashlimit-name wg_handshake"

\$IPT -t nat -D POSTROUTING -s \$SUB_NET ! -o \$WG_FACE -j MASQUERADE
\$IPT -D INPUT -i \$WG_FACE -j ACCEPT
\$IPT -D INPUT -p udp --dport \$WG_PORT -m conntrack --ctstate NEW -m hashlimit \$RATE -j ACCEPT
\$IPT -D INPUT -p udp --dport \$WG_PORT -m conntrack --ctstate NEW -j DROP
\$IPT -D INPUT -p udp --dport \$WG_PORT -j ACCEPT
\$IPT -D FORWARD -i \$WG_FACE -m conntrack --ctstate NEW,RELATED,ESTABLISHED -j ACCEPT
\$IPT -D FORWARD -o \$WG_FACE -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
$c2c_del
exit 0
EOF

	chmod 700 "$WG_DIR/add-nat.sh" "$WG_DIR/del-nat.sh"

	# ── Server wg0.conf ───────────────────────────────────────────────────────
	cat > "$WG_CONF" << EOF
[Interface]
Address = $vpn_server_ip/$vpn_prefix
MTU = $mtu
PostUp = $WG_DIR/add-nat.sh
PostDown = $WG_DIR/del-nat.sh
ListenPort = $port
PrivateKey = $server_priv
EOF
	chmod 600 "$WG_CONF"

	# ── First client ──────────────────────────────────────────────────────────
	client_priv=$(wg genkey)
	client_pub=$(echo "$client_priv" | wg pubkey)
	client_psk=$(wg genpsk)
	first_client_ip="${vpn_net_base}.2"

	write_peer_to_conf "$first_client" "$client_pub" "$client_psk" "$first_client_ip"
	echo "$first_client $client_pub $first_client_ip" >> "$CLIENTS_FILE"
	chmod 600 "$CLIENTS_FILE"
	write_client_conf "$first_client" "$first_client_ip" "$client_priv" "$client_psk"

	echo
	if systemctl enable --now wg-quick@wg0; then
		echo "Finished! WireGuard is running."
	else
		echo "WireGuard was configured, but the service failed to start."
		echo "Check the cause with: journalctl -u wg-quick@wg0"
	fi
	echo "Installed version: $(get_wireguard_version)"
	show_qr "$first_client"

# ── Management Menu ───────────────────────────────────────────────────────────

else
	echo "WireGuard is already installed."
	echo "Installed version: $(get_wireguard_version)"
	echo
	echo "Select an option:"
	echo "   1) Add a new client"
	echo "   2) Revoke an existing client"
	echo "   3) Show client QR code / config path"
	echo "   4) Update WireGuard"
	echo "   5) Remove WireGuard"
	echo "   6) Exit"
	read -p "Option: " option
	until [[ "$option" =~ ^[1-6]$ ]]; do
		echo "$option: invalid selection."
		read -p "Option: " option
	done

	case "$option" in

		1)
			echo
			echo "Provide a name for the new client:"
			read -p "Name: " unsanitized_client
			client=$(sanitize_name "$unsanitized_client")
			while [[ -z "$client" || -e "$CLIENTS_DIR/$client.conf" ]] \
				|| grep -q "^$client " "$CLIENTS_FILE" 2>/dev/null; do
				echo "$client: invalid name or already exists."
				read -p "Name: " unsanitized_client
				client=$(sanitize_name "$unsanitized_client")
			done

			if ! client_ip=$(next_client_ip); then
				echo
				echo "No free addresses left in the VPN subnet. Revoke a client first."
				exit 1
			fi
			client_priv=$(wg genkey)
			client_pub=$(echo "$client_priv" | wg pubkey)
			client_psk=$(wg genpsk)

			# Apply live without restart
			if wg show wg0 > /dev/null 2>&1; then
				psk_file=$(mktemp)
				chmod 600 "$psk_file"
				echo "$client_psk" > "$psk_file"
				wg set wg0 peer "$client_pub" preshared-key "$psk_file" allowed-ips "$client_ip/32"
				rm -f "$psk_file"
			fi

			write_peer_to_conf "$client" "$client_pub" "$client_psk" "$client_ip"
			echo "$client $client_pub $client_ip" >> "$CLIENTS_FILE"
			write_client_conf "$client" "$client_ip" "$client_priv" "$client_psk"

			echo
			echo "Client $client added (IP: $client_ip)."
			show_qr "$client"
		;;

		2)
			select_client "Select the client to revoke:"

			echo
			read -p "Confirm revocation of '$client'? [y/N]: " revoke
			until [[ "$revoke" =~ ^[yYnN]?$ ]]; do
				echo "$revoke: invalid selection."
				read -p "Confirm revocation of '$client'? [y/N]: " revoke
			done

			if [[ "$revoke" =~ ^[yY]$ ]]; then
				wg set wg0 peer "$client_pub" remove 2>/dev/null
				remove_peer_from_conf "$client_pub"
				rm -f "$CLIENTS_DIR/$client.conf"
				sed -i "/^$client /d" "$CLIENTS_FILE"
				echo; echo "$client revoked!"
			else
				echo; echo "Revocation aborted!"
			fi
		;;

		3)
			select_client "Select a client:"
			show_qr "$client"
		;;

		4)
			update_wireguard
		;;

		5)
			echo
			read -p "Confirm WireGuard removal? [y/N]: " remove
			until [[ "$remove" =~ ^[yYnN]?$ ]]; do
				echo "$remove: invalid selection."
				read -p "Confirm WireGuard removal? [y/N]: " remove
			done
			if [[ "$remove" =~ ^[yY]$ ]]; then
				systemctl disable --now wg-quick@wg0
				rm -f /etc/sysctl.d/99-wireguard-forward.conf
				apt-get remove --purge -y wireguard wireguard-tools
				rm -rf "$WG_DIR"
				echo; echo "WireGuard removed!"
			else
				echo; echo "Removal aborted!"
			fi
		;;

		6) exit ;;
	esac
fi
