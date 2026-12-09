{
  config,
  lib,
  pkgs,
  ...
}:

let
  # Client ranges, the render gid and the pinned image, rendered by Ansible
  # (templates/site.nix.j2) into the build/deploy copy of this tree; never committed.
  # Secrets are NOT in here: everything a Nix expression touches ends up in /nix/store,
  # which is world-readable. Jellyfin keeps its own users in /config.
  site = import ./site.nix;

  # ── State ─────────────────────────────────────────────────────────────────
  # Keep in step with roles/tenant/jellyfin/vars/main.yml (tests/ checks them).
  stateDir = "/var/lib/jellyfin";
  # Database, settings, metadata and artwork. On the rootfs (SSD), not ZFS: Jellyfin
  # writes here on every playback and scan, which would keep the RAID-Z disks awake.
  configDir = "${stateDir}/config";
  # Transcode segments and image cache; regenerable, also on the SSD.
  cacheDir = "${stateDir}/cache";
  # The library itself: frontpanel-dataset/Jellyfin on the pool, bind-mounted by Proxmox
  # (mp0 in host_vars/jellyfin.yml) and handed to the container read-only.
  mediaDir = "/mnt/jellyfin";

  # Jellyfin's HTTP server, plain HTTP. Internal only: no TLS, no edge, no public name.
  httpPort = 8096;

  # The container runs as this uid/gid. The CT maps uid/gid 1000 onto the host's
  # `diwangs` (idmap in host_vars/jellyfin.yml), who owns frontpanel-dataset/Jellyfin, so
  # files dropped in over SMB (nas) are readable without loosening their modes.
  uid = 1000;
  gid = 1000;

  portRules =
    proto: ports:
    lib.concatMapStrings (p: ''
      ip6tables -A nixos-fw -p ${proto} --dport ${toString p} -s ${site.lanPrefix} -j nixos-fw-accept
      iptables -A nixos-fw -p ${proto} --dport ${toString p} -s ${site.lanPrefix4} -j nixos-fw-accept
    '') ports;
in
{
  # Defaults are what we want: manageNetwork = false leaves systemd-networkd
  # enabled (we add the eth3 config below) and manageHostName = false picks the
  # hostname up from the /etc/hostname Proxmox writes.
  proxmoxLXC.enable = true;

  # ── Networking ────────────────────────────────────────────────────────────
  # eth3 is the backend NIC (VLAN 3), dual-stack: backend keeps IPv4, and TV and
  # streaming-stick clients often speak nothing else. ip=manual/ip6=manual, so networkd
  # owns addressing. The 10- prefix sorts ahead of anything Proxmox drops in. networkd
  # processes RAs in userspace and installs the default route itself, which matters here:
  # Docker turns this guest into a forwarding host and the kernel then ignores RAs
  # (docker/for-linux#844).
  systemd.network.networks."10-eth3" = {
    matchConfig.Name = "eth3";
    networkConfig = {
      DHCP = "yes";
      IPv6AcceptRA = true;
    };
    # The router's IPv4 reservation (host_jellyfin_v4) is keyed on the MAC (pinned in
    # host_vars/jellyfin.yml), so identify by it rather than by networkd's default DUID.
    dhcpV4Config.ClientIdentifier = "mac";
    # Pinned DHCPv6 client identity, so the router's static lease (host_jellyfin in
    # host_vars/prydwen.yml, hostid 23: Nextcloud's old slot) can be written before the
    # container first boots, as for hass and iot. DUIDType=vendor prepends "00:02";
    # 00:00:ab:11 is systemd's enterprise number (43793), then "jellyf" in ASCII and
    # 0x0067 (103, the vmid), giving DUID 00020000ab116a656c6c79660067. IAID 0x6a656c6c
    # ("jell") is the %-suffix odhcpd records on the lease's duid.
    dhcpV6Config = {
      DUIDType = "vendor";
      DUIDRawData = "00:00:ab:11:6a:65:6c:6c:79:66:00:67";
      IAID = 1785031788; # 0x6a656c6c
    };
  };

  # Jellyfin runs with host networking (client autodiscovery answers from the backend
  # link itself), so its listeners are ordinary host sockets covered by nixos-fw; there is
  # no Docker DNAT to bypass it. nixos-fw is rebuilt on every firewall (re)start, so -A
  # stays idempotent. Home LANs only: 8096 and the extra UDP ports.
  networking.firewall.extraCommands =
    portRules "tcp" [ httpPort ] + portRules "udp" site.extraUdpPorts;

  time.timeZone = "America/New_York";

  # ── Access ────────────────────────────────────────────────────────────────
  # No inbound SSH: Ansible manages this guest through the Proxmox host with
  # `pct exec` (group_vars/tenant_lxc.yml), and an operator gets a root shell with
  # `pct enter 103`. Overrides proxmox-lxc.nix's default of a socket-activated sshd.
  services.openssh.enable = false;

  # Ansible needs an interpreter on the target; NixOS ships none by default. curl is for
  # checking the API by hand.
  environment.systemPackages = [
    pkgs.python3
    pkgs.curl
  ];

  # ── Nix ───────────────────────────────────────────────────────────────────
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # ── iGPU ──────────────────────────────────────────────────────────────────
  # Proxmox creates /dev/dri/renderD128 (dev0) with this container-side gid. Pinned here
  # so the group, dev0 and the container's --group-add can never disagree.
  users.groups.render.gid = site.renderGid;

  # ── Docker ────────────────────────────────────────────────────────────────
  # Same daemon settings the Debian guests get from roles/common/docker_host:
  # NAT66 via ip6tables, IPv6 on the bridges, and per-container log rotation
  # (Docker's default never rotates; a single container log once filled a rootfs).
  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      ip6tables = true;
      default-network-opts.bridge."com.docker.network.enable_ipv6" = "true";
      log-driver = "json-file";
      log-opts = {
        max-size = "50m";
        max-file = "3";
      };
    };
  };

  virtualisation.oci-containers.backend = "docker";

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0755 root root -"
    "d ${configDir} 0700 ${toString uid} ${toString gid} -"
    "d ${cacheDir} 0700 ${toString uid} ${toString gid} -"
  ];

  # ── Jellyfin ──────────────────────────────────────────────────────────────
  # The official image, pinned by tag and digest (defaults/main.yml). It bundles
  # jellyfin-ffmpeg with Intel's iHD VA-API/QSV driver, so hardware transcoding needs only
  # the render node. Not --privileged.
  virtualisation.oci-containers.containers.jellyfin = {
    image = site.image;
    log-driver = "json-file";
    user = "${toString uid}:${toString gid}";
    volumes = [
      "${configDir}:/config"
      "${cacheDir}:/cache"
      "${mediaDir}:/media:ro"
    ];
    environment.TZ = config.time.timeZone;
    extraOptions = [
      "--network=host"
      "--device=/dev/dri/renderD128:/dev/dri/renderD128"
      "--group-add=${toString site.renderGid}"
      "--health-cmd=curl -fsS -o /dev/null http://localhost:${toString httpPort}/health || exit 1"
      "--health-interval=30s"
      "--health-timeout=10s"
      "--health-retries=3"
      "--health-start-period=120s"
    ];
  };
}
