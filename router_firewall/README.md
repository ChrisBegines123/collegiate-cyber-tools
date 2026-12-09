# VyOS Hardening Script (NCCDC)

`vyos-harden.sh` is a template for locking down a VyOS router/firewall at
the start of an NCCDC round. It's built from the strongest pieces of what
past teams' scripts did, merged into one reusable file instead of several
one-off scripts hardcoded to someone else's IP scheme.

Targets **VyOS 1.4/1.5** (the global `firewall ipv4 forward/input/output
filter` model — not the older `firewall name X` + per-interface
`firewall in name X` syntax).

## What it does

1. Sets hostname, domain, login banners, NTP, and remote syslog.
2. Points DNS forwarding at known-good upstream resolvers.
3. Hardens SSH (modern ciphers/MAC/KEX), disables Telnet and HTTP.
4. Removes rarely-needed conntrack helper modules (common pivot/abuse vector).
5. Puts the router in **default-deny** on INPUT, OUTPUT, and FORWARD, for
   both IPv4 and IPv6.
6. Opens only:
   - established/related and ICMP everywhere,
   - SSH to the router itself from your internal networks only,
   - LAN → WAN outbound on your configured LAN interfaces,
   - each scored service you listed, to exactly the host/port it needs —
     with everything else to that host explicitly dropped.
7. Leaves a `BLOCKED-IPS` network-group wired into both INPUT and FORWARD
   so you can null-route red team IPs during the round with one command.

## Before you run it

Edit the `CONFIG` block at the top of `vyos-harden.sh`:

- `WAN_IFACE` / `LAN_IFACES` — your actual interface names.
- `NTP_SERVER`, `SYSLOG_SERVER`, `DNS_UPSTREAM_*`, `DOMAIN_NAME` — your infra.
- `INTERNAL_NETS` — the subnets allowed to SSH into the router.
- `SERVICES` — one `"name:ip:proto:port"` entry per scored service this
  router fronts. Add as many as you need.
- `BLOCKED_IPS` — leave empty at the start; fill in as red team is spotted.
- `ROTATE_VYOS_PASSWORD` — set `true` to be prompted for a new password
  interactively (never type a real password into the file itself).
- `DISABLE_SSH_PASSWORD_AUTH` — leave `false` until you've confirmed
  key-based SSH access works. Flipping this on too early **will lock you
  out** if key auth isn't actually working.

## Running it

```bash
chmod +x vyos-harden.sh
./vyos-harden.sh
```

Run it directly on the VyOS box — it calls `configure` itself, so don't
run it from inside an existing configure session.

## After it runs

```
show firewall
show firewall statistics
show interfaces
```

Confirm every scored service still passes traffic before you walk away.
The script ends with a block of copy/paste commands (not executed) for:

- adding a blocked IP live without re-running the whole script,
- opening a port you forgot, fast,
- an emergency rollback if scoring breaks and you can't find the bad rule,
- removing a rogue account,
- dumping current router state for situational awareness.

## Notes / things this deliberately does NOT do

- Does **not** auto-disable password SSH auth — that's opt-in only, see above.
- Does **not** hardcode a password anywhere — rotation is interactive.
- Does **not** touch IPv6 beyond default-deny + the minimum needed for
  neighbor discovery, since most NCCDC environments are IPv4-only. If you
  actually run IPv6 services, extend the IPv6 FORWARD section the same way
  the IPv4 `SERVICES` loop does.
- Does **not** include a Suricata/IDS config — bolt that on separately if
  your router is also your sensor.
