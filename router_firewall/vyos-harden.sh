#!/bin/vbash
#
# vyos-harden.sh — NCCDC VyOS router hardening & segmentation template
# Target: VyOS 1.4/1.5 (global ipv4/ipv6 filter syntax, not the legacy
# "firewall name X" + "interfaces ethernet ethX firewall in name X" model)
#
# Edit the CONFIG section below for your competition network, then run
# directly on the router as root/vyos user:
#
#   chmod +x vyos-harden.sh
#   ./vyos-harden.sh
#
# The script enters configure mode itself — do not run it from inside
# an existing "configure" session.

source /opt/vyatta/etc/functions/script-template

# ============================================================
# CONFIG — edit everything in this block for your environment
# ============================================================

# Interfaces
WAN_IFACE=eth0
LAN_IFACES=(eth1 eth2)

# Core services
NTP_SERVER=172.16.101.1
SYSLOG_SERVER=172.20.242.20
SYSLOG_PORT=514
DNS_UPSTREAM_1=8.8.8.8
DNS_UPSTREAM_2=8.8.4.4
DOMAIN_NAME=ccdc.local

# Internal/trusted ranges — used for SSH/DNS access-to-the-router rules
INTERNAL_NETS=(172.16.101.0/24 172.16.102.0/24)

# Scored services this router fronts: "name:ip:proto:port"
# One line per allowed (host, protocol, port) triple. Add as many as you need.
SERVICES=(
  "AD-DNS-TCP:172.16.101.10:tcp:53"
  "AD-DNS-UDP:172.16.101.10:udp:53"
  "WEB-HTTP:172.16.101.20:tcp:80"
  "WEB-HTTPS:172.16.101.20:tcp:443"
  "MAIL-SMTP:172.16.101.30:tcp:25"
  "MAIL-POP3:172.16.101.30:tcp:110"
  "FTP-CTRL:172.16.101.40:tcp:21"
)

# Known-bad IPs to null-route immediately (fill in as red team is spotted).
# Safe to leave empty at the start of the round.
BLOCKED_IPS=()

# Toggles
ROTATE_VYOS_PASSWORD=false   # prompts interactively if true — never hardcode a password here
HARDEN_SSH_CIPHERS=true
DISABLE_SSH_PASSWORD_AUTH=false   # only flip to true once SSH keys are confirmed working — this can lock you out

# ============================================================
# END CONFIG
# ============================================================

configure

# --- Password rotation (interactive, optional) ---------------------------
if [ "$ROTATE_VYOS_PASSWORD" = true ]; then
    read -sp "New password for vyos user: " VYOS_NEWPASS; echo
    set system login user vyos authentication plaintext-password "$VYOS_NEWPASS"
fi

# --- System identity / banners / time / logging --------------------------
set system host-name vyos-router
set system domain-name $DOMAIN_NAME
set system login banner pre-login "Authorized access only. All activity is monitored and logged."
set system login banner post-login "Unauthorized access is prohibited."
set system ntp server $NTP_SERVER prefer
set system syslog global facility all level info
set system syslog host $SYSLOG_SERVER facility all level info
set system syslog host $SYSLOG_SERVER port $SYSLOG_PORT
set system syslog host $SYSLOG_SERVER protocol udp

# --- DNS forwarding --------------------------------------------------------
set service dns forwarding name-server $DNS_UPSTREAM_1
set service dns forwarding name-server $DNS_UPSTREAM_2

# --- SSH hardening ----------------------------------------------------------
set service ssh port 22
if [ "$HARDEN_SSH_CIPHERS" = true ]; then
    set service ssh ciphers aes256-ctr
    set service ssh ciphers aes192-ctr
    set service ssh ciphers aes128-ctr
    set service ssh key-exchange curve25519-sha256
    set service ssh mac hmac-sha2-512
    set service ssh mac hmac-sha2-256
fi
if [ "$DISABLE_SSH_PASSWORD_AUTH" = true ]; then
    set service ssh disable-password-authentication
fi
delete service telnet
delete service http

# --- Reduce conntrack helper abuse ------------------------------------------
delete system conntrack modules h323
delete system conntrack modules pptp
delete system conntrack modules sip
delete system conntrack modules sqlnet
delete system conntrack modules tftp

# --- Firewall groups --------------------------------------------------------
for net in "${INTERNAL_NETS[@]}"; do
    set firewall group network-group INTERNAL network $net
done

if [ ${#BLOCKED_IPS[@]} -gt 0 ]; then
    for ip in "${BLOCKED_IPS[@]}"; do
        set firewall group network-group BLOCKED-IPS network ${ip}/32
    done
fi

# --- Default-deny posture ---------------------------------------------------
set firewall ipv4 forward filter default-action drop
set firewall ipv4 input filter default-action drop
set firewall ipv4 output filter default-action drop
set firewall ipv6 forward filter default-action drop
set firewall ipv6 input filter default-action drop
set firewall ipv6 output filter default-action drop

# --- INPUT filter (traffic destined to the router itself) ------------------
set firewall ipv4 input filter rule 10 action accept
set firewall ipv4 input filter rule 10 state established
set firewall ipv4 input filter rule 10 state related
set firewall ipv4 input filter rule 10 description "allow established/related"

set firewall ipv4 input filter rule 20 action drop
set firewall ipv4 input filter rule 20 state invalid
set firewall ipv4 input filter rule 20 log
set firewall ipv4 input filter rule 20 description "drop invalid"

set firewall ipv4 input filter rule 30 action accept
set firewall ipv4 input filter rule 30 protocol icmp
set firewall ipv4 input filter rule 30 description "allow ICMP"

set firewall ipv4 input filter rule 40 action accept
set firewall ipv4 input filter rule 40 protocol tcp
set firewall ipv4 input filter rule 40 destination port 22
set firewall ipv4 input filter rule 40 source group network-group INTERNAL
set firewall ipv4 input filter rule 40 description "allow SSH from internal only"

set firewall ipv4 input filter rule 50 action accept
set firewall ipv4 input filter rule 50 protocol udp
set firewall ipv4 input filter rule 50 destination port 123
set firewall ipv4 input filter rule 50 description "allow NTP"

if [ ${#BLOCKED_IPS[@]} -gt 0 ]; then
    set firewall ipv4 input filter rule 5 action drop
    set firewall ipv4 input filter rule 5 source group network-group BLOCKED-IPS
    set firewall ipv4 input filter rule 5 log
    set firewall ipv4 input filter rule 5 description "drop known-bad sources"
fi

# --- OUTPUT filter (traffic the router originates) --------------------------
set firewall ipv4 output filter rule 10 action accept
set firewall ipv4 output filter rule 10 state established
set firewall ipv4 output filter rule 10 state related
set firewall ipv4 output filter rule 10 description "allow established/related"

set firewall ipv4 output filter rule 20 action accept
set firewall ipv4 output filter rule 20 protocol udp
set firewall ipv4 output filter rule 20 destination port 53
set firewall ipv4 output filter rule 20 description "allow DNS out"

set firewall ipv4 output filter rule 21 action accept
set firewall ipv4 output filter rule 21 protocol tcp
set firewall ipv4 output filter rule 21 destination port 53
set firewall ipv4 output filter rule 21 description "allow DNS out"

set firewall ipv4 output filter rule 30 action accept
set firewall ipv4 output filter rule 30 protocol udp
set firewall ipv4 output filter rule 30 destination port 123
set firewall ipv4 output filter rule 30 description "allow NTP out"

set firewall ipv4 output filter rule 40 action accept
set firewall ipv4 output filter rule 40 protocol icmp
set firewall ipv4 output filter rule 40 description "allow ICMP out"

# --- FORWARD filter (traffic passing through the router) -------------------
set firewall ipv4 forward filter rule 10 action accept
set firewall ipv4 forward filter rule 10 state established
set firewall ipv4 forward filter rule 10 state related
set firewall ipv4 forward filter rule 10 description "allow established/related"

set firewall ipv4 forward filter rule 20 action drop
set firewall ipv4 forward filter rule 20 state invalid
set firewall ipv4 forward filter rule 20 log
set firewall ipv4 forward filter rule 20 description "drop invalid"

set firewall ipv4 forward filter rule 30 action accept
set firewall ipv4 forward filter rule 30 protocol icmp
set firewall ipv4 forward filter rule 30 description "allow ICMP"

if [ ${#BLOCKED_IPS[@]} -gt 0 ]; then
    set firewall ipv4 forward filter rule 40 action drop
    set firewall ipv4 forward filter rule 40 source group network-group BLOCKED-IPS
    set firewall ipv4 forward filter rule 40 log
    set firewall ipv4 forward filter rule 40 description "drop known-bad sources"
fi

# LAN -> WAN outbound for every configured LAN interface
rulenum=100
for lan in "${LAN_IFACES[@]}"; do
    set firewall ipv4 forward filter rule $rulenum action accept
    set firewall ipv4 forward filter rule $rulenum inbound-interface name $lan
    set firewall ipv4 forward filter rule $rulenum outbound-interface name $WAN_IFACE
    set firewall ipv4 forward filter rule $rulenum description "allow $lan -> $WAN_IFACE outbound"
    rulenum=$((rulenum + 10))
done

# Scored services: one allow rule per service, plus a trailing deny-all for
# every host that appears in SERVICES so nothing else reaches that host.
rulenum=1000
declare -A seen_hosts
for entry in "${SERVICES[@]}"; do
    IFS=':' read -r name ip proto port <<< "$entry"
    set firewall ipv4 forward filter rule $rulenum action accept
    set firewall ipv4 forward filter rule $rulenum destination address $ip
    set firewall ipv4 forward filter rule $rulenum protocol $proto
    set firewall ipv4 forward filter rule $rulenum destination port $port
    set firewall ipv4 forward filter rule $rulenum description "ALLOW $name"
    rulenum=$((rulenum + 10))
    seen_hosts[$ip]=1
done

denynum=$((rulenum + 900))
for ip in "${!seen_hosts[@]}"; do
    set firewall ipv4 forward filter rule $denynum action drop
    set firewall ipv4 forward filter rule $denynum destination address $ip
    set firewall ipv4 forward filter rule $denynum description "DROP all other traffic to $ip"
    denynum=$((denynum + 10))
done

# --- IPv6: default-deny with just the essentials ----------------------------
set firewall ipv6 forward filter rule 10 action accept
set firewall ipv6 forward filter rule 10 state established
set firewall ipv6 forward filter rule 10 state related
set firewall ipv6 forward filter rule 10 description "allow established/related"

set firewall ipv6 forward filter rule 20 action accept
set firewall ipv6 forward filter rule 20 protocol icmpv6
set firewall ipv6 forward filter rule 20 description "allow ICMPv6 (needed for neighbor discovery)"

set firewall ipv6 input filter rule 10 action accept
set firewall ipv6 input filter rule 10 state established
set firewall ipv6 input filter rule 10 state related

set firewall ipv6 input filter rule 20 action accept
set firewall ipv6 input filter rule 20 protocol icmpv6

set firewall ipv6 output filter rule 10 action accept
set firewall ipv6 output filter rule 10 state established
set firewall ipv6 output filter rule 10 state related

set firewall ipv6 output filter rule 20 action accept
set firewall ipv6 output filter rule 20 protocol icmpv6

# --- Commit & save -----------------------------------------------------------
commit
save
exit

echo "Done. Run 'show firewall' and 'show firewall statistics' to verify."

# ============================================================
# QUICK REFERENCE — not executed, for use during the round
# ============================================================
#
# Add a known-bad IP on the fly (no need to re-run this script):
#   configure
#   set firewall group network-group BLOCKED-IPS network <IP>/32
#   commit
#   save
#
# Open a port you forgot, immediately:
#   configure
#   set firewall ipv4 forward filter rule <unused-number> action accept
#   set firewall ipv4 forward filter rule <unused-number> destination address <IP>
#   set firewall ipv4 forward filter rule <unused-number> protocol tcp
#   set firewall ipv4 forward filter rule <unused-number> destination port <PORT>
#   commit
#   save
#
# EMERGENCY ROLLBACK if scoring breaks and you can't find the bad rule:
#   configure
#   set firewall ipv4 forward filter default-action accept
#   commit
#   (now hunt for the bad rule with 'show firewall', then set default back to drop)
#
# Remove a rogue/red-team-created local account:
#   configure
#   delete system login user <username>
#   commit
#   save
#
# Dump current state for situational awareness:
#   show interfaces
#   show firewall
#   show nat source rules
#   show nat destination rules
#   show ip route
#   show users
