{
  config,
  lib,
  pkgs,
  ...
}:

let
  # Public identity and upstream addresses, rendered by Ansible (templates/site.nix.j2)
  # into the build/deploy copy of this tree; never committed. Secrets are NOT in here:
  # everything a Nix expression touches ends up in /nix/store, which is world-readable.
  site = import ./site.nix;

  # Runtime-only credentials. Plain strings on purpose: a Nix `path` literal would be
  # copied into the store. The DNS-01 token is written by Ansible (tasks/secrets.yml) as
  # root:root 0400 from the vault; the bouncer's LAPI key is generated in the guest.
  secretsDir = "/var/lib/edge/secrets";
  cloudflareTokenFile = "${secretsDir}/cloudflare-token";
  bouncerStateDir = "edge-bouncer";
  bouncerEnvFile = "/var/lib/${bouncerStateDir}/envoy-bouncer.env";

  # ── Certificate ───────────────────────────────────────────────────────────
  # One wildcard, *.us.<public_domain>, over Cloudflare DNS-01, so issuance and renewal
  # need no inbound port. Lives in /var/lib/acme/<certName>, readable by the envoy group.
  certName = "us-wildcard";
  certDir = "/var/lib/acme/${certName}";
  # Envoy reads the certificate through file-based SDS. watched_directory: a move into
  # certDir makes Envoy re-read both files, which the ACME postRun below triggers after
  # every renewal (the ACME unit itself rewrites the files in place).
  sdsFile = pkgs.writeText "edge-certificate-sds.json" (
    builtins.toJSON {
      resources = [
        {
          "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret";
          name = "wildcard";
          tls_certificate = {
            certificate_chain.filename = "${certDir}/fullchain.pem";
            private_key.filename = "${certDir}/key.pem";
            watched_directory.path = certDir;
          };
        }
      ];
    }
  );

  # ── Envoy ─────────────────────────────────────────────────────────────────
  accessLogDir = "/var/log/envoy";
  accessLogPath = "${accessLogDir}/access.log";
  # envoy-proxy-bouncer binds every address (port only); nixos-fw keeps both ports
  # closed, and Envoy reaches the gRPC one on loopback. Away from CrowdSec's LAPI (8080).
  bouncerPort = 8090;
  bouncerHttpPort = 8091; # its captcha endpoints, unused
  envoy = import ./envoy.nix {
    inherit
      lib
      site
      accessLogPath
      bouncerPort
      ;
    sdsPath = "${sdsFile}";
  };

  # ── CrowdSec ──────────────────────────────────────────────────────────────
  crowdsecLapi = "127.0.0.1:8080";
  appsecListen = "127.0.0.1:7422";
  envoyProxyBouncer = pkgs.callPackage ./pkgs/envoy-proxy-bouncer.nix { };
  bouncerName = "envoy";
  cscli = lib.getExe' config.services.crowdsec.package "cscli";

  # The OWASP CRS runs out-of-band (alerts only, the equivalent of ModSecurity's
  # DetectionOnly) until site.appsecCrsInband flips it to blocking. Virtual patching
  # (known CVEs, few false positives) is in-band from the start.
  crsCollection = if site.appsecCrsInband then "crowdsecurity/crs-4.31-inband" else "crowdsecurity/crs-4.31";
in
{
  # Defaults are what we want: manageNetwork = false leaves systemd-networkd
  # enabled (we add the eth6 config below) and manageHostName = false picks the
  # hostname up from the /etc/hostname Proxmox writes.
  proxmoxLXC.enable = true;

  # ── Networking ────────────────────────────────────────────────────────────
  # eth6 is the dmz NIC (VLAN 6), addressed by networkd only (ip6=manual on the netif).
  # networkd processes RAs in userspace and installs the default route itself.
  systemd.network.networks."10-eth6" = {
    matchConfig.Name = "eth6";
    networkConfig = {
      DHCP = "ipv6";
      IPv6AcceptRA = true;
    };
    # Pin the DHCPv6 client identity so the router's static lease (host_edge in
    # host_vars/prydwen.yml) can be written before this container has ever booted,
    # exactly as for matrix and seafile. DUIDType=vendor prepends the type ("00:02") and
    # this data supplies the enterprise number (00:00:ab:11 = 43793, systemd's) plus an
    # 8-byte identifier, giving DUID 00020000ab11656467650000006e. The identifier is
    # "edge" in ASCII followed by 0x0000006e (110, the vmid). IAID 0x65646765 ("edge") is
    # pinned for the same reason; odhcpd records it as the %-suffix on the lease's duid.
    dhcpV6Config = {
      DUIDType = "vendor";
      DUIDRawData = "00:00:ab:11:65:64:67:65:00:00:00:6e";
      IAID = 1701078885; # 0x65646765, the "%65646765" suffix on the lease's duid
    };
  };

  # ── Exposure ──────────────────────────────────────────────────────────────
  # Envoy listens on the host directly; what reaches it is decided by the router
  # (Allow-Edge* for IPv6, DNAT-Edge-* through Jool for IPv4). 443/udp is HTTP/3, 8555 the
  # Frigate WebRTC relay, 80 only while staging. nftables so the CrowdSec bouncer's sets
  # live beside nixos-fw: a banned address is dropped on every port and protocol.
  networking.nftables.enable = true;
  networking.firewall = {
    allowedTCPPorts = [
      443
      8555
    ]
    ++ lib.optional (!site.httpsOnly) 80;
    allowedUDPPorts = [ 443 ];
  };

  # ── Access ────────────────────────────────────────────────────────────────
  # No inbound SSH: Ansible manages this guest through the Proxmox host with
  # `pct exec` (group_vars/tenant_lxc.yml), and an operator gets a root shell with
  # `pct enter 110`. Overrides proxmox-lxc.nix's default of a socket-activated sshd.
  services.openssh.enable = false;

  # Ansible needs an interpreter on the target; NixOS ships none by default. curl for
  # the role's in-guest checks (tasks/services.yml).
  environment.systemPackages = [
    pkgs.python3
    pkgs.curl
  ];

  # ── Nix ───────────────────────────────────────────────────────────────────
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  systemd.tmpfiles.rules = [
    "d /var/lib/edge 0755 root root -"
    "d ${secretsDir} 0700 root root -"
  ];

  # ── Certificate (lego) ────────────────────────────────────────────────────
  security.acme = {
    acceptTerms = true;
    defaults.email = site.acmeEmail;
    certs.${certName} = {
      domain = "*.us.${site.publicDomain}";
      dnsProvider = "cloudflare";
      # The guest resolves through the router's DoH forwarders; ask Cloudflare's
      # resolver directly whether the TXT record is visible. Its IPv6 address: this guest
      # is IPv6-only, and 1.1.1.1 is unreachable ("could not find the start of authority").
      dnsResolver = "[2606:4700:4700::1111]:53";
      credentialFiles.CF_DNS_API_TOKEN_FILE = cloudflareTokenFile;
      keyType = "rsa4096";
      group = "envoy";
      # Hot-reload Envoy: the files were rewritten in place, so give watched_directory
      # the move it waits for. Runs as root in certDir after each new certificate; the
      # marker takes the certificate's owner, or the next order (running as acme) fails
      # to chmod a root-owned file in its own directory.
      postRun = ''
        touch .envoy-reload.tmp
        chown --reference=fullchain.pem .envoy-reload.tmp
        chmod 0640 .envoy-reload.tmp
        mv -f .envoy-reload.tmp .envoy-reload
      '';
    };
  };

  # Without the token the order cannot succeed; skip it (quietly) until Ansible has
  # installed the file. acme-us-wildcard.service still lays down a self-signed
  # placeholder, so Envoy can start before the first real certificate.
  systemd.services."acme-order-renew-${certName}".unitConfig.ConditionPathExists = cloudflareTokenFile;

  # ── Envoy ─────────────────────────────────────────────────────────────────
  services.envoy = {
    enable = true;
    # Upstream's release binary. nixpkgs' source build (pkgs.envoy) is unusable here: 1.40.2
    # passes `--mode validate` but refuses to start ("compiled GIT SHA is invalid. Invalid
    # build.", no version stamp), and older pins were never built by Hydra (hours of Bazel).
    package = pkgs.envoy-bin;
    inherit (envoy) settings;
    # The SDS file names runtime paths under /var/lib/acme that do not exist in the build
    # sandbox; the module's validation then only warns. tests/test_nixos_config.py and
    # tasks/services.yml validate against real files instead.
    requireValidConfig = false;
  };

  # A static user (not the module's DynamicUser), so the certificate and the access log
  # can be shared through the envoy group: ACME writes the key group-readable, and
  # CrowdSec joins the group to read the log.
  users.users.envoy = {
    isSystemUser = true;
    group = "envoy";
  };
  users.groups.envoy = { };

  systemd.services.envoy = {
    # The certificate (or its self-signed placeholder) must exist before Envoy loads SDS.
    wants = [ "acme-${certName}.service" ];
    after = [ "acme-${certName}.service" ];
    restartTriggers = [ sdsFile ];
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "envoy";
      Group = "envoy";
      Restart = lib.mkForce "on-failure";
      RestartSec = "2s";
      # Group-readable access log for CrowdSec.
      UMask = lib.mkForce "0027";
      LogsDirectoryMode = "0750";
      # Hot restart is not used; a restart drops in-flight connections, a new
      # certificate does not (SDS).
      LimitNOFILE = 65536;
    };
  };

  # Envoy reopens its access log on SIGUSR1.
  services.logrotate = {
    enable = true;
    settings.envoy-access = {
      files = accessLogPath;
      frequency = "daily";
      rotate = 14;
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      create = "0640 envoy envoy";
      postrotate = "systemctl kill --signal=SIGUSR1 envoy.service";
    };
  };

  # ── CrowdSec ──────────────────────────────────────────────────────────────
  # The security engine reads Envoy's access log (nginx format) and runs the AppSec
  # component (WAF) that envoy-proxy-bouncer asks about every request. Bans go to the
  # nftables bouncer (every port and protocol, QUIC and the 8555 relay included) and
  # to envoy-proxy-bouncer (403 at the proxy). Registered with the central API: signals
  # are shared, the community blocklist comes back. No console enrollment.
  services.crowdsec = {
    enable = true;
    name = "edge";
    autoUpdateService = true;
    extraGroups = [
      "systemd-journal"
      "envoy"
    ];
    readOnlyPaths = [ accessLogDir ];

    hub = {
      collections = [
        "crowdsecurity/linux"
        "crowdsecurity/nginx"
        "crowdsecurity/appsec-virtual-patching"
        crsCollection
      ];
      parsers = [ "crowdsecurity/whitelists" ];
    };

    settings = {
      config.api.server = {
        listen_uri = crowdsecLapi;
        # Inside data_dir: crowdsec-setup may write nowhere else.
        online_client.credentials_path = "/var/lib/crowdsec/data/online_api_credentials.yaml";
      };

      acquisitions = [
        {
          source = "file";
          filenames = [ accessLogPath ];
          # Parsed as nginx: the access log format is nginx's "combined".
          labels.type = "nginx";
        }
        {
          source = "appsec";
          name = "edge-appsec";
          listen_addr = appsecListen;
          appsec_configs = [
            # Not crowdsecurity/appsec-default: it names out-of-band rules
            # (crowdsecurity/experimental-*) the hub does not install, which crowdsec 1.8.2
            # treats as fatal. virtual-patching is the same in-band CVE set without them.
            "crowdsecurity/virtual-patching"
            # Each CRS collection ships an AppSec config of the same name.
            crsCollection
          ];
          labels.type = "appsec";
        }
      ];

      # BunkerWeb's bad behavior, kept as it was tuned here: only 400, 405 (and nginx's
      # 444, which Envoy has no equivalent of) count; 401/403/404/429 are routine answers
      # from these APIs. 10 within a minute bans for a day (profiles below).
      scenarios = [
        {
          type = "leaky";
          name = "edge/http-bad-behavior";
          description = "Repeated 400/405 answers to one client";
          filter = "evt.Meta.log_type == 'http_access-log' && evt.Meta.http_status in ['400', '405']";
          groupby = "evt.Meta.source_ip";
          capacity = 10;
          leakspeed = "6s";
          blackhole = "1m";
          labels = {
            service = "http";
            type = "scan";
            behavior = "http:scan";
            label = "HTTP bad behavior";
            remediation = true;
            confidence = 1;
            spoofable = 0;
            classification = [ "attack.T1595" ];
          };
        }
      ];

      # The home networks (ULA) and the edge itself are never banned. Home clients that
      # come in over their GUA are not covered: the prefix is dynamic.
      parsers.s02Enrich = [
        {
          name = "edge/whitelists";
          description = "Home ULAs and loopback";
          whitelist = {
            reason = "home network";
            ip = [
              "::1"
              "127.0.0.1"
            ];
            cidr = [ site.homeUlaPrefix ];
          };
        }
      ];

      # Scenarios that alert but do not ban yet: 404s, 401/403s and bursts of GETs are
      # normal for Matrix, Seafile and Home Assistant clients, and the CRS out-of-band
      # matches are the DetectionOnly stage. Promote with `cscli simulation disable` and
      # then here, once `cscli alerts list` shows no false positives.
      simulation = {
        simulation = false;
        exclusions = [
          "crowdsecurity/http-probing"
          "crowdsecurity/http-crawl-non_statics"
          "crowdsecurity/http-generic-bf"
          "LePresidente/http-generic-401-bf"
          "LePresidente/http-generic-403-bf"
        ]
        ++ lib.optional (!site.appsecCrsInband) "crowdsecurity/crowdsec-appsec-outofband";
      };

      profiles = [
        {
          name = "edge_bad_behavior";
          filters = [ "Alert.Remediation == true && Alert.GetScenario() == 'edge/http-bad-behavior'" ];
          decisions = [
            {
              type = "ban";
              duration = "24h";
            }
          ];
          on_success = "break";
        }
        {
          name = "default_ip_remediation";
          filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Ip'" ];
          decisions = [
            {
              type = "ban";
              duration = "4h";
            }
          ];
          on_success = "break";
        }
        {
          name = "default_range_remediation";
          filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Range'" ];
          decisions = [
            {
              type = "ban";
              duration = "4h";
            }
          ];
          on_success = "break";
        }
      ];
    };
  };

  services.crowdsec-firewall-bouncer = {
    enable = true;
    registerBouncer.enable = true;
    settings = {
      mode = "nftables";
      api_url = "http://${crowdsecLapi}";
    };
  };

  # ── envoy-proxy-bouncer ───────────────────────────────────────────────────
  # Envoy's ext_authz backend: LAPI decisions (403) and the AppSec WAF. Its LAPI key is
  # generated here (the same way the firewall bouncer's module does it) and handed over
  # as an environment file, the only way the bouncer takes it.
  systemd.services.envoy-bouncer-register = {
    description = "Register envoy-proxy-bouncer with the local CrowdSec API";
    wantedBy = [ "multi-user.target" ];
    after = [ "crowdsec.service" ];
    wants = [ "crowdsec.service" ];
    path = [ pkgs.jq ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # As CrowdSec's own user, like the firewall bouncer's register unit: cscli writes
      # to the engine's SQLite database, which must stay owned by that user.
      User = config.services.crowdsec.user;
      Group = config.services.crowdsec.group;
      DynamicUser = true;
      StateDirectory = bouncerStateDir;
      StateDirectoryMode = "0700";
      ReadWritePaths = [ "/var/lib/crowdsec" ];
      UMask = "0077";
    };
    script = ''
      set -eu
      registered=$(${cscli} bouncers list --output json \
        | jq -e --arg n ${bouncerName} 'any(.[]; .name == $n)' >/dev/null && echo yes || echo no)
      if [ "$registered" = yes ] && [ -s ${bouncerEnvFile} ]; then
        exit 0
      fi
      [ "$registered" = yes ] && ${cscli} bouncers delete ${bouncerName}
      key=$(${cscli} bouncers add --output raw -- ${bouncerName})
      printf 'ENVOY_BOUNCER_BOUNCER_APIKEY=%s\nENVOY_BOUNCER_WAF_APIKEY=%s\n' "$key" "$key" \
        > ${bouncerEnvFile}.tmp
      mv ${bouncerEnvFile}.tmp ${bouncerEnvFile}
    '';
  };

  systemd.services.envoy-bouncer = {
    description = "CrowdSec bouncer for Envoy (ext_authz)";
    wantedBy = [ "multi-user.target" ];
    after = [
      "crowdsec.service"
      "envoy-bouncer-register.service"
    ];
    wants = [ "crowdsec.service" ];
    requires = [ "envoy-bouncer-register.service" ];
    environment = {
      ENVOY_BOUNCER_SERVER_GRPCPORT = toString bouncerPort;
      ENVOY_BOUNCER_SERVER_HTTPPORT = toString bouncerHttpPort;
      ENVOY_BOUNCER_BOUNCER_LAPIURL = "http://${crowdsecLapi}";
      ENVOY_BOUNCER_BOUNCER_NAME = bouncerName;
      ENVOY_BOUNCER_WAF_ENABLED = "true";
      ENVOY_BOUNCER_WAF_APPSECURL = "http://${appsecListen}";
      # Envoy appends the real peer to X-Forwarded-For (use_remote_address); the bouncer
      # takes the rightmost address that is not a trusted proxy.
      ENVOY_BOUNCER_TRUSTEDPROXIES = "127.0.0.1/32,::1/128";
    };
    serviceConfig = {
      ExecStart = "${lib.getExe envoyProxyBouncer} serve";
      EnvironmentFile = bouncerEnvFile;
      Restart = "on-failure";
      RestartSec = "2s";
      DynamicUser = true;
      CapabilityBoundingSet = [ "" ];
      LockPersonality = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
    };
  };

  # The release this container was first built against; do not bump on upgrade.
  system.stateVersion = "26.11";
}
