# Edge (public HTTP(S) edge: Envoy + CrowdSec)

> Hostnames below use `example.org` for the hosting zone (`vault_public_domain`); the
> real value is in `group_vars/all/vault.yml`.

LXC 110 in the dmz is the TLS-terminating edge for every public web service. It runs native
NixOS services, with no Docker:

- **Envoy**: TLS, HTTP/1.1, HTTP/2 and HTTP/3, routing, per-client rate limits, method and
  body limits, security headers, and the L4 relay for Frigate's WebRTC.
- **CrowdSec**: reads Envoy's access log and runs the **AppSec** component (the WAF).
  - The **nftables bouncer** drops banned addresses on every port.
  - **envoy-proxy-bouncer**, Envoy's `ext_authz` backend, checks each request against
    CrowdSec's decisions and AppSec.
- **lego** (`security.acme`): the `*.us` wildcard over Cloudflare DNS-01.

It replaced BunkerWeb (nginx + ModSecurity in Docker) on the same vmid and address.

| Hostname | Origin (plain HTTP on its ULA) |
|---|---|
| `matrix.us.example.org` | matrix (CT106) `fd5a:715f:1edc:a706::27` — nginx → tuwunel |
| `hermes.us.example.org` | hermes-gateway (CT108) `fd5a:715f:1edc:a706::29` — nginx → CT107 dashboard |
| `seafile.us.example.org` | seafile (CT109) `fd5a:715f:1edc:a706::2a` — Seafile's own nginx |
| `dav.us.example.org` | dav (CT111) `fd5a:715f:1edc:a706::2c` — Radicale, via a host nginx stream relay |
| `hass.us.example.org` | hass (CT113) `[fd5a:715f:1edc:a703::24]:8123`. The exception: Home Assistant on its **backend** ULA and port 8123, over the router's dmz → backend forwarding (see `roles/tenant/hass/README.md`) |

Envoy also relays **Frigate's IPv4 WebRTC media** at L4 (`tcp_proxy`) to go2rtc on Frigate's
dmz ULA (`edge_frigate_webrtc_upstream`). That traffic is the router's WAN IPv4, port 8555,
TCP only, arriving through Jool. IPv6 WebRTC skips the edge: the router opens Frigate's dmz
GUA directly (`roles/tenant/frigate/README.md`).

## How traffic arrives

- **DNS**: `matrix.us`, `hermes.us`, `seafile.us`, `dav.us`, `hass.us` and `frigate-webrtc.us` are
  **CNAMEs** to `edge.us.example.org` (`edge_hostname`). The router's ddns keeps that name's
  records current: AAAA from the edge's dmz lease (`ddns.edge`), A from the router's WAN address
  (`ddns.edge4`). A DNS-only HTTPS record `1 . alpn="h3"` at `edge.us` gives first visits QUIC
  through the service CNAMEs.
- **IPv6**: wan → the edge's GUA on UDP and TCP 443 (`Allow-Edge-QUIC` and `Allow-Edge` in
  `host_vars/prydwen.yml`).
- **IPv4**: wan4 UDP and TCP 443 forward to `192.168.64.2:64443` (`DNAT-Edge-*`). Jool's
  static mappings send both to port 443 on the edge's stable ULA (`fd5a:715f:1edc:a706::2b`).
  TCP 8555 follows the same path via translator port 64555.
- **Client addresses**: Envoy listens on the host, so it sees the real peer. IPv6 clients appear
  as themselves. IPv4 clients appear as `64:ff9b::<their IPv4>`, distinct per client, so bans,
  rate limits and logs still work. Envoy appends the peer to `X-Forwarded-For`
  (`use_remote_address`, no trusted hops), so origins that trust the edge take the rightmost
  entry, and it overwrites `X-Real-IP` with the peer.

| | |
|---|---|
| vmid / hostname | 110 / `edge` (unprivileged, `nesting=1` for the Nix sandbox) |
| dmz address | `fd5a:715f:1edc:a706::2b` (pinned DHCPv6 lease `host_edge`); IPv6 only |
| Ports | 443/udp (HTTP/3), 443/tcp (HTTP/2, and HTTP/1.1 except for dav and seafile), 8555/tcp (WebRTC relay); 80/tcp only while staging |
| TLS | TLS 1.3 only, `X25519MLKEM768` with a `P-384` fallback; one RSA 4096 `*.us.example.org` wildcard from Let's Encrypt over Cloudflare **DNS-01** |
| Guest OS | NixOS; everything in `files/nixos/` |

## Layout

Same architecture as `roles/tenant/seafile`: the flake in `files/nixos/` *is* the image.
`tasks/build_template.yml` builds it on the workstation, and `tasks/nixos.yml` runs
`nixos-rebuild switch` in the guest. `site.nix` (rendered from `templates/site.nix.j2`,
gitignored) holds the hostnames, the ACME contact, the origins' ULAs (from the inventory), the
staging toggle and the CRS mode. It contains no secrets.

| File | What |
|---|---|
| `files/nixos/configuration.nix` | System: networking, firewall (nftables), ACME, the Envoy unit, CrowdSec, both bouncers |
| `files/nixos/envoy.nix` | The whole Envoy config as plain data, including the per-site policy table (`sites`). No `pkgs`, so tests can evaluate it alone |
| `files/nixos/pkgs/envoy-proxy-bouncer.nix` | [envoy-proxy-bouncer](https://github.com/kdwils/envoy-proxy-bouncer), not in nixpkgs; pinned tag |

| Unit | Role |
|---|---|
| `envoy` | The proxy. Runs as the static `envoy` user (the cert and access log are shared through its group). Package: `envoy-bin`, upstream's release binary (nixpkgs' source build 1.40.2 refuses to start: "compiled GIT SHA is invalid") |
| `acme-us-wildcard` / `acme-order-renew-us-wildcard` | Self-signed placeholder on first boot, then lego. The order skips itself until the token file exists |
| `crowdsec` (+ `crowdsec-setup`, `crowdsec-update-hub` daily) | Security engine and local API on `127.0.0.1:8080`, AppSec on `127.0.0.1:7422` |
| `crowdsec-firewall-bouncer` | nftables sets `crowdsec-blacklists` / `crowdsec6-blacklists`, dropped on input |
| `envoy-bouncer` (+ `envoy-bouncer-register`) | ext_authz gRPC on 8090, captcha HTTP on 8091 (unused). Both ports are closed in nixos-fw. Its LAPI key is generated in the guest into `/var/lib/edge-bouncer/` |

## Routing and policy (`envoy.nix`)

- **TCP 443** has one filter chain per site, chosen by SNI. Each chain serves only its own site,
  and any other authority on that connection gets **421**. There is no default chain, so an
  unknown or missing SNI gets no certificate.
- **HTTP/2-only sites** (`http1 = false`: dav, seafile): their TCP chain also requires `h2` in
  the ClientHello's ALPN, advertises only `h2`, and runs an HTTP/2-only codec. An HTTP/1.1-only
  or no-ALPN client gets no chain and the connection closes before the handshake, so it never
  reaches the access log; count it with `listener.[::]_443.no_filter_chain_match` on the admin
  endpoint. Check with `curl --http1.1` (refused) and `curl --http2` (served). Revert a site by
  dropping its `http1 = false`.
- **UDP 443 (HTTP/3)** has one chain with every site, so browsers can coalesce the `*.us` names.
  Unknown authorities get 421.
- **Per site** (`sites` in `envoy.nix`):

  | Site | Methods (else 405) | Body limit | Rate/client | Idle timeout | Websockets |
  |---|---|---|---|---|---|
  | matrix | GET POST HEAD PUT DELETE OPTIONS | 20 MiB | 20/s | 120 s (`/sync` long-polls) | no |
  | hermes | + PATCH | 20 MiB | 20/s | 3600 s | yes |
  | seafile | + PATCH | none | 200/s (sync bursts) | 1200 s | no |
  | dav | + PROPFIND PROPPATCH REPORT MKCOL MKCALENDAR COPY MOVE | 50 MiB | 30/s | 60 s | no |
  | hass | + PATCH | 1 GiB (backups) | 50/s; `/api/webhook/` 200/s; frontend files 1000/s | 3600 s | yes |

  - **Rate**: a token bucket per client address (`local_ratelimit` with a wildcard
    `remote_address` descriptor). The burst is twice the rate, and over it the client gets 429
    at once (nginx's `limit_req` queued instead). HA's frontend files (`/frontend_latest/`,
    `/frontend_es5/`, `/static/`, `/local/`) get 1000/s: its service worker precaches ~1,200
    chunks at once, and one 429 keeps the frontend from starting.
  - **Body**: enforced on `Content-Length` (413) by a small Lua filter. Chunked uploads fall
    through to the origin's own limit.
  - **Idle timeout**: the time without a byte either way. Routes have no overall timeout, so
    long downloads and websockets are not cut.
  - **Websockets** (hermes, hass) work over all three versions: HTTP/1.1 `Upgrade`, and
    extended CONNECT over HTTP/2 (RFC 8441, `allow_connect`) and HTTP/3 (RFC 9220,
    `allow_extended_connect`). The origin always gets an HTTP/1.1 `Upgrade`. HTTP/2 and HTTP/3
    websockets carry no `Sec-WebSocket-Key`, which the origins' handshakes require (400
    without it), so the `websocket_key` Lua filter adds a fixed one to upgrades that lack it
    and drops the matching `Sec-WebSocket-Accept` from the answer. Envoy marks
    `allow_extended_connect` work-in-progress: outside its threat model and security support,
    and it logs a warning about it at startup.
    Browsers use extended CONNECT only on a connection they already hold. Chrome and Firefox
    don't support it over HTTP/3 yet, so from an HTTP/3 page they still open a separate
    HTTP/1.1 connection for the socket; Safari 26 uses HTTP/3. Native clients mostly stay
    on HTTP/1.1 (OkHttp, used by the HA Android app, only upgrades over HTTP/1.1).
- **Seafile CORS**: the origin `http://localhost` (Obsidian on Android, for the Seafile Sync
  plugin's "Use fetch" mode) may call Seafile cross-origin, without credentials, with the
  plugin's headers (`cors` in `envoy.nix`). Envoy answers those preflights itself (seahub
  would answer 403 and the file server 400) and sets `Access-Control-Allow-Origin` on the
  responses. Other origins get Seafile's own headers, unchanged.
- **Seafile**: `/seafhttp` (file transfer) skips the WAF entirely. Envoy streams request and
  response bodies anyway. `X-Forwarded-Protocol` is stripped from requests, because seahub's
  gunicorn rejects it next to `X-Forwarded-Proto`.
- **Home Assistant**: `/api/backup/upload` is inspected without buffering the body. Its
  Permissions-Policy allows autoplay, fullscreen, media-playback-while-not-visible, microphone and
  picture-in-picture for itself (the camera card needs them). Every other site denies every feature.
- **Response headers**: HSTS, `nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy` and
  a baseline CSP are added only when the origin sends none. `Server` and `X-Powered-By` are
  removed. `Alt-Svc: h3=":443"` is added.
- **Access log**: `/var/log/envoy/access.log` in nginx "combined" format (that is what
  CrowdSec's nginx parser reads), rotated daily by logrotate (Envoy reopens it on SIGUSR1).

## CrowdSec

`ext_authz` runs on every request except Seafile's `/seafhttp`. The bouncer answers from
CrowdSec's decision cache (403 for banned clients) and forwards the request to AppSec. It sends
up to 1 MiB of body; a longer body goes truncated, never refused.

**Fail closed**: if the bouncer is down or still syncing at startup, requests get **503**.

- **WAF (AppSec)**:
  - `crowdsecurity/virtual-patching` (known CVEs) blocks in-band. Not `appsec-default`: it
    names `crowdsecurity/experimental-*` rules the hub doesn't install, and CrowdSec refuses
    to start over it.
  - The OWASP CRS (`crowdsecurity/crs-4.31`) runs **out-of-band**: it alerts and does not
    block. This is the old ModSecurity `DetectionOnly`. Its ban scenario
    (`crowdsecurity/crowdsec-appsec-outofband`) is in simulation.
  - When `cscli alerts list` shows no false positives from normal use, set
    `edge_appsec_crs_inband: true` (`defaults/main.yml`). That installs `crs-4.31-inband` and
    makes the CRS block.
- **Log scenarios**: `crowdsecurity/nginx` (its parser reads Envoy's log) with the base HTTP
  scenarios, plus `edge/http-bad-behavior`. That one carries over BunkerWeb's bad behavior:
  ten 400/405 answers to one client within a minute ban it for 24 h. 401/403/404/429 are
  routine on these APIs and don't count.
- **In simulation** (they alert, but don't ban): `http-probing` (404s), `http-crawl-non_statics`,
  `http-generic-bf` and the generic 401/403 brute-force scenarios. All of them misread normal
  Matrix, Seafile, HA and DAV clients until proven otherwise.
  - To promote one, remove it from `simulation.exclusions` in `configuration.nix` and rebuild.
  - `cscli simulation status` shows the current state.
- **Never banned**: the home ULA /48 (`homeUlaPrefix`, derived from the edge's address) and
  loopback. Home clients that come in over their GUA are not covered, because the prefix is
  dynamic.
- **Central API**: the engine registers with CrowdSec's central API (`cscli capi status`).
  That shares signals (attacker IP, scenario, time) and pulls the community blocklist. There
  is no Console enrollment.
- **Ban durations**: `edge/http-bad-behavior` bans for 24 h, everything else for 4 h
  (`profiles` in `configuration.nix`).

Day-to-day, in the guest (`pct enter 110`):

```sh
cscli metrics                      # acquisition: lines read/parsed from access.log; appsec hits
cscli alerts list                  # what fired (simulated alerts included, marked)
cscli decisions list               # active bans (add --origin CAPI for the community list)
cscli decisions delete --ip <ip>   # unban
cscli explain --file /var/log/envoy/access.log --type nginx | less   # parser walkthrough
journalctl -u envoy -u envoy-bouncer -u crowdsec
curl -s 'http://[::1]:9901/stats?filter=ratelimit|ext_authz'          # Envoy admin (loopback only)
```

## Settings that matter

- **Wildcard via DNS-01** (`security.acme.certs.us-wildcard`, `keyType = "rsa4096"`): issuance
  and renewal need no inbound port. The propagation check asks Cloudflare's resolver directly
  (`2606:4700:4700::1111`; this guest is IPv6-only, so `1.1.1.1` is unreachable), because the
  guest's own resolvers go through the router's DoH forwarders.
- **Certificate reload**: Envoy reads the certificate through file-based SDS, watching
  `/var/lib/acme/us-wildcard`. lego rewrites the files in place, so the ACME `postRun`
  does a `mv` into that directory, and Envoy then re-reads them with no restart.
- **Origins** are plain HTTP on their ULAs. Each origin's firewall admits port 80 from this
  guest's ULA only (`site.edgeAddress` there, from `hostvars['edge']`).
  - Home Assistant listens on 8123 on its backend ULA, admitted from this guest and the home
    LANs. HA trusts `X-Forwarded-For` from this guest only.

## Exposure

nixos-fw (nftables) opens TCP 443 and 8555 and UDP 443, plus TCP 80 only while staging. The
Envoy admin endpoint, CrowdSec's API and AppSec, and the bouncer's ports all listen on loopback
or stay closed. WAN TCP 80 is closed.

To expose the port 80 redirect during staging, apply
`ansible-playbook playbooks/configure.yml --limit edge,prydwen -e '{"public_https_only":false}'`.
Run the same playbook without the override to close WAN TCP 80 again.

## Trade-offs accepted

- **The home addresses are public**: `edge.us` publishes the router's IPv4 and the edge's GUA,
  and therefore the `/56`. A volumetric flood would saturate the home line, and the ISP is the
  only mitigation. The realistic risks are at the application level, which CrowdSec covers.
- **No per-IP connection limit** (nginx's `limit_conn`): Envoy has none. Rate limits and
  CrowdSec bans cover abuse.
- **Cookie flags are the origins' own**: BunkerWeb added `HttpOnly`/`SameSite` to every
  cookie; Envoy does not rewrite them.
- **The WAF depends on a third-party bouncer** (a single maintainer). It is pinned by tag and
  hash, and fails closed.
- **Remote WebRTC over IPv4 is TCP-only**, so it stalls more than UDP on lossy mobile networks.
  LAN clients still use UDP on the dmz ULA.

## Secrets

- **The Cloudflare API token** is reused by decision from the router's DDNS
  (`vault_openwrt_cloudflare_api_token`, needs `Zone:DNS:Edit`).
  - It is rendered only into `/var/lib/edge/secrets/cloudflare-token` (root, 0400) and
    handed to lego by systemd `LoadCredential`.
  - The same token also controls the router's DDNS records.
- **Everything else is generated in the guest**: CrowdSec's machine and central-API
  credentials, and both bouncer keys. A recreated guest simply registers again.

## Router (`host_vars/prydwen.yml`)

- **`host_edge` lease**:
  - hostid `2b`;
  - DUID `00020000ab11656467650000006e` (`edge` + vmid `0x0000006e`);
  - IAID `0x65646765` (`edge`);
  - mac `BC:24:11:B0:0B:6E`.

  All of it is pinned in the image or in `host_vars/edge.yml`, and `tests/` checks that they agree.
- **`prydwen_jool_inbound` + `redirect_edge_*`** carry inbound IPv4 through Jool (see above).
- **`ddns.edge` / `ddns.edge4`** keep `edge.us` current. The ddns script finds the lease by
  hostname `edge`.
- **The BunkerWeb-era names** (`Allow-BunkerWeb*`, `DNAT-BunkerWeb-*`, the `bunkerweb` lease) are
  in `prydwen_uci_absent_sections`. You can drop them once the router has been reconciled.

## First run / migration from BunkerWeb

The guest is recreated rather than converted, because its hostname cannot change in place. Expect
downtime from step 3 until the certificate is issued in step 5.

1. **Baseline**: before touching anything, save what BunkerWeb serves, to diff against later.
   - `curl -sI https://<site>/` for every site, plus one error page.
   - `openssl s_client` output for the TLS handshake.
2. **Offline checks**: run `ansible-lint` and the tests below.
3. **Router**: `ansible-playbook playbooks/configure.yml --limit prydwen`. Don't wrap it in
   `timeout`: a killed run leaves half-applied state.
   - This installs the renamed rules, the new lease and the ddns match, and removes the old names.
   - From here the old guest no longer gets its lease.
4. **Remove the old guest**: on sentinel-lp, `pct stop 110 && pct destroy 110`.
   - Optionally delete the old `nixos-bunkerweb_*` templates from
     `/var/lib/vz/template/cache`.
5. **Recreate and configure the edge**:
   - `ansible-playbook playbooks/init_proxmox.yml --limit sentinel-lp` recreates CT110 from
     the new image.
   - Then `ansible-playbook playbooks/configure.yml --limit edge`.
   - The role waits until every site answers over TLS 1.3 with the real certificate.
6. **Re-render the origins**: `configure.yml --limit matrix,hermes-gateway,seafile,dav,hass`
   re-renders their `edgeAddress` from `hostvars['edge']`. The value is unchanged.
7. **Check the router**: `ubus call dhcp ipv6leases` shows `edge` on `::2b`, and the `edge` /
   `edge4` ddns updaters still resolve.

Verify (from outside the house, ideally a phone off Wi-Fi, over IPv4 and IPv6):

- **TLS**:
  - `openssl s_client -connect <site>:443 -servername <site> -tls1_3 -groups X25519MLKEM768`
    shows `*.us.example.org`. Repeat with `-groups secp384r1`.
  - An unknown SNI gets no handshake. A matching SNI with a different `Host` gets 421.
- **HTTP versions**:
  - `curl --http3-only`, `--http2` and `--http1.1` against every site.
  - Diff the response headers against the step 1 baseline.
- **Apps**:
  - Matrix: the federation tester, client sync, and the Hermes bot's sync.
  - The Hermes dashboard and its WebSockets.
  - HA: the frontend, `/api/websocket`, a backup upload, and the real client IP in HA's log.
  - Seafile: desktop sync of a large file.
  - Radicale: CalDAV/CardDAV.
  - Frigate: remote WebRTC over IPv4.
- **CrowdSec**:
  - Run `cscli metrics` and check that access.log lines are parsed.
  - From a throwaway external address, `curl -X TRACE` one site more than 10 times
    (405s). It should show up in `cscli decisions list`, and be dropped on TCP and QUIC.
    Then `cscli decisions delete`.
- **AppSec**:
  - `curl https://<site>/.env` should get 403 from virtual patching.
  - A CRS test such as `?q=<script>alert(1)</script>` passes, but appears in `cscli alerts list`.

## Upgrading

- **nixpkgs** (Envoy via `envoy-bin`, CrowdSec, the firewall bouncer): run `nix flake update`
  in `files/nixos`, run the tests, then `configure.yml --limit edge`.
  - To return to nixpkgs' source-built `envoy`, first check that the new pin's build is in
    the binary cache (`https://cache.nixos.org/<hash>.narinfo` for
    `nixosConfigurations.edge.pkgs.envoy.outPath`), since building it locally takes hours of
    Bazel and tens of GB. Then check that it actually starts: `--mode validate` does not run
    the build-stamp check that 1.40.2 failed.
- **envoy-proxy-bouncer**:
  - Bump `version` in `pkgs/envoy-proxy-bouncer.nix`.
  - Set `hash` and `vendorHash` to `lib.fakeHash`, build, and copy in what Nix reports.
  - Check its configuration keys against the release notes.
- **CRS**: the collection name is versioned (`crowdsecurity/crs-4.31`). When the hub ships a
  newer one, change `crsCollection` in `configuration.nix`.
- **Hub content** (parsers, scenarios, virtual patches) updates itself daily
  (`crowdsec-update-hub.timer`).

## Tests

`python3 -m unittest discover -s roles/tenant/edge/tests`:

- `EdgeWiring` (PyYAML only) checks the DHCPv6 identity against the router lease, the renamed
  router rules, and the inventory and origin references.
- `NixosConfig` evaluates the flake with a placeholder `site.nix`. It is skipped without Nix.
- `EDGE_ENVOY_VALIDATE=1` also runs `envoy --mode validate` on the generated config with a
  throwaway certificate (needs `openssl`).
- `EDGE_NIX_BUILD=1` builds the system closure.
