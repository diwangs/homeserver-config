# Frigate

> Hostnames below use `example.org` (the hosting zone, `vault_public_domain`) and
> `example.com` (the Matrix `server_name`, `vault_matrix_server_name`) as
> placeholders; the real values are in `group_vars/all/vault.yml`.

## Network Configuration

The container uses **host networking**, so go2rtc sees this guest's real addresses. Every
service listens on every interface; an **nftables policy in the guest**
(`templates/nftables.conf.j2`, applied by `tasks/firewall.yml` before the container is
created) keeps each port on its VLAN and drops everything else inbound:

| Port | Listens on | Allowed on | Purpose |
|------|------------|------------|---------|
| 5000 | IPv4 (Frigate's nginx) | loopback only | Unauth web UI (+ MSE, WebRTC signaling). IPv4-only; Caddy fronts it. |
| 5000 | `[fd5a:715f:1edc:a703::22]` (Caddy) | backend (VLAN 3) | Caddy IPv6 -> IPv4 proxy to the UI |
| 8971 | IPv4 (Frigate's nginx) | loopback only | Authenticated web UI |
| 8554 | all | backend (VLAN 3) | go2rtc RTSP restream |
| 1984 | all | backend (VLAN 3) | go2rtc web UI / API (unauthenticated, can run `exec:` sources) |
| 8555/tcp+udp | all | **dmz (VLAN 6)**, and the internet on the dmz GUA | **WebRTC media** |

- Caddy bridges IPv6 -> IPv4 because Frigate's nginx UIs (5000, 8971) are IPv4-only; go2rtc
  (1984, 8554, 8555) is IPv6-capable.
- Nothing is allowed in on eth4 (iot VLAN): Frigate only connects out, to the cameras and MQTT.
- **WebRTC** (`defaults/main.yml`):
  - **IPv6, LAN and remote: direct to go2rtc, UDP or TCP.** go2rtc gathers its own host
    candidates, limited to the dmz NIC (`frigate_webrtc_interface`, go2rtc's
    `webrtc.filters.interfaces`): the dmz ULA for the LAN and the dmz GUA `::22` for remote
    clients. The GUA follows ISP prefix changes by itself, no STUN needed. The router opens
    WAN -> `::22` 8555 (`rule_frigate_webrtc` in `host_vars/prydwen.yml`).
  - **IPv4, remote: through the BunkerWeb edge, TCP only.** This guest's IPv4 is private
    (iot VLAN, behind the router's NAT), so the one listed candidate, `stun:8555`, is the
    router's WAN IPv4, found by asking Cloudflare's STUN server, then Google's
    (`frigate_webrtc_stun_servers`, IPv4 literals so the query can't go over IPv6). The
    router forwards WAN tcp 8555 through Jool to the edge (CT110), whose nginx stream server
    relays it to `[fd5a:715f:1edc:a706::22]:8555`. No UDP over IPv4, so media stalls more on
    lossy IPv4-only networks.
  - **Patched go2rtc.** `tasks/go2rtc.yml` builds go2rtc on this guest from the exact upstream
    commit Frigate bundles plus `frigate_go2rtc_patches` (`files/`), and bind-mounts it over the
    bundled binary. The play fails if a new `frigate_image` bundles a different go2rtc than
    `frigate_go2rtc_version`; drop each patch once upstream has the fix.
    - `go2rtc-udp-ipv6.patch`: stock go2rtc 1.9.14 can't open its per-address UDP listeners on
      IPv6 (it formats `ip:port` without brackets and discards the error), so the IPv6-only dmz
      NIC got no UDP on 8555.
    - `go2rtc-candidate-order.patch`: go2rtc sent the configured `stun:8555` candidate and its own
      gathered ones from two goroutines, so their order was a race. Firefox settles on the first
      pair that answers within milliseconds, so it took IPv4 TCP through the edge instead of
      direct IPv6 UDP about two times in three. The configured candidates now follow the gathered
      ones (after gathering completes, at most a second).
  - **Prefix changes.** go2rtc binds those UDP listeners once, at startup. A systemd timer
    (`go2rtc-udp-watchdog.timer`, every minute) compares them with eth6's current global addresses
    and restarts only go2rtc (its s6 service in the container) when they differ, so a new GUA gets
    UDP within about a minute. TCP needs nothing: it listens on `[::]` and follows on its own.
    `journalctl -u go2rtc-udp-watchdog` shows every restart with the old and new address sets.
  - Every candidate is a literal IP, so it works in every browser (Firefox ignores hostname
    candidates that aren't mDNS `.local` names, RFC 8839).
  - Signaling (SDP exchange) still goes through Home Assistant behind the edge; 8555 only
    completes ICE and DTLS for sessions negotiated there.

## Config

Frigate's config (`/mnt/frigate/config/config.yaml` on the CIFS share, `/config` in the
container) is **owned by this repo**: `templates/config.yaml.j2`, rendered by
`tasks/frigate.yml`. Edits made in Frigate's UI are overwritten on the next run, so change
the template instead. A changed config restarts Frigate (handler); the previous file is kept
beside it as a timestamped backup (`backup: true`). Credentials come from the vault:
`vault_frigate_cam_indoor_stream` / `vault_frigate_cam_outdoor_stream` (full RTSP URLs,
camera logins included). MQTT goes to Mosquitto in the iot CT (`roles/tenant/iot`) as user
`frigate`, with `vault_iot_mqtt_password_frigate` (see `vars/main.yml`).

## Subnets
- VLAN 3 -> backend (mgmt + web UIs); LXC at `fd5a:715f:1edc:a703::22`
- VLAN 4 -> iot (for connecting to cameras)
- VLAN 6 -> dmz (WebRTC media / port 8555 only); LXC at `fd5a:715f:1edc:a706::22` (and the
  GUA `::22` under the delegated prefix, opened to the internet for 8555 only)

NOTE: in multi-interface host, the DHCP server (`odhcpd`) uses both DUID and MAC to distinguish interfaces