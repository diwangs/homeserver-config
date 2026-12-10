"""Checks of the edge NixOS configuration (Envoy + CrowdSec, LXC 110).

Run from the repo root: python3 -m unittest discover -s roles/tenant/edge/tests

EdgeWiring needs only PyYAML: it guards the invariants that span files (the pinned DHCPv6
identity against the router's lease, the renamed router rules). NixosConfig evaluates (does
not build) the flake the same way build_template.yml and the in-guest `nixos-rebuild` do
(a `path:` copy of files/nixos with a rendered site.nix beside it and the committed
flake.lock, with --no-update-lock-file) and asserts on the resulting option values. It is
skipped when `nix` is missing or the locked inputs cannot be fetched.

Opt-in, both slow:
  EDGE_ENVOY_VALIDATE=1  runs `envoy --mode validate` on the generated config with a
                         throwaway certificate (needs `openssl` on PATH; fetches envoy from
                         the binary cache)
  EDGE_NIX_BUILD=1       builds the system closure
"""

import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

try:
    import yaml
except ImportError:  # EdgeWiring is skipped without it
    yaml = None

ROOT = Path(__file__).resolve().parents[4]
NIX_DIR = ROOT / "roles/tenant/edge/files/nixos"
NIX = shutil.which("nix")

# What templates/site.nix.j2 renders to, with placeholder values.
SITE = """{
  acmeEmail = "ops@example.org";
  publicDomain = "example.org";
  httpsOnly = true;
  appsecCrsInband = false;
  matrixHostName = "matrix.us.example.org";
  hermesHostName = "hermes.us.example.org";
  seafileHostName = "seafile.us.example.org";
  davHostName = "dav.us.example.org";
  hassHostName = "hass.us.example.org";
  matrixUpstream = "fd5a:715f:1edc:a706::27";
  hermesUpstream = "fd5a:715f:1edc:a706::29";
  seafileUpstream = "fd5a:715f:1edc:a706::2a";
  davUpstream = "fd5a:715f:1edc:a706::2c";
  hassUpstream = "fd5a:715f:1edc:a703::24";
  frigateWebrtcUpstream = "fd5a:715f:1edc:a706::22";
  homeUlaPrefix = "fd5a:715f:1edc::/48";
}
"""
FLAKE_ARGS = ["--no-update-lock-file", "--extra-experimental-features", "nix-command flakes"]
HOSTS = {
    "matrix": "matrix.us.example.org",
    "hermes": "hermes.us.example.org",
    "seafile": "seafile.us.example.org",
    "dav": "dav.us.example.org",
    "hass": "hass.us.example.org",
}
UPSTREAMS = {
    "origin_matrix": ("fd5a:715f:1edc:a706::27", 80),
    "origin_hermes": ("fd5a:715f:1edc:a706::29", 80),
    "origin_seafile": ("fd5a:715f:1edc:a706::2a", 80),
    "origin_dav": ("fd5a:715f:1edc:a706::2c", 80),
    "origin_hass": ("fd5a:715f:1edc:a703::24", 8123),
    "frigate_webrtc": ("fd5a:715f:1edc:a706::22", 8555),
    "crowdsec_bouncer": ("127.0.0.1", 8090),
}


def stage(site=SITE):
    tmp = tempfile.TemporaryDirectory()
    shutil.copytree(NIX_DIR, tmp.name, dirs_exist_ok=True)
    (Path(tmp.name) / "site.nix").write_text(site)
    return tmp


def endpoint(cluster):
    sock = cluster["load_assignment"]["endpoints"][0]["lb_endpoints"][0]["endpoint"]["address"]["socket_address"]
    return sock["address"], sock["port_value"]


def hcm(filter_chain):
    (f,) = [f for f in filter_chain["filters"] if f["name"] == "envoy.filters.network.http_connection_manager"]
    return f["typed_config"]


def http_filter(manager, name):
    return next(f["typed_config"] for f in manager["http_filters"] if f["name"] == name)


@unittest.skipUnless(yaml, "PyYAML not installed")
class EdgeWiring(unittest.TestCase):
    def load(self, path):
        return yaml.safe_load((ROOT / path).read_text())

    def test_dhcpv6_identity_matches_router_lease(self):
        nix = (NIX_DIR / "configuration.nix").read_text()
        raw = re.search(r'DUIDRawData = "([0-9a-f:]+)";', nix).group(1)
        iaid = int(re.search(r"IAID = (\d+);", nix).group(1))
        duid = "0002" + raw.replace(":", "")
        (lease,) = [s for s in self.load("host_vars/prydwen.yml")["prydwen_uci_sections"] if s.get("name") == "host_edge"]
        self.assertEqual(lease["find"], {"name": "edge"})
        self.assertEqual(lease["value"]["duid"], [f"{duid}%{iaid:08x}"])
        self.assertEqual(lease["value"]["hostid"], "2b")
        # Readable like the other guests: "edge" + vmid 110, IAID "edge".
        self.assertEqual(bytes.fromhex(raw.replace(":", "")[8:]), b"edge\x00\x00\x00\x6e")
        self.assertEqual(iaid.to_bytes(4, "big"), b"edge")
        cfg = self.load("host_vars/edge.yml")["proxmox_lxc"]
        self.assertEqual((cfg["vmid"], cfg["hostname"], cfg["template_role"]), (110, "edge", "edge"))
        mac = re.search(r"hwaddr=([0-9A-F:]+)", cfg["netif"]["net6"]).group(1)
        self.assertEqual(lease["value"]["mac"], [mac])

    def test_router_names_renamed_and_old_ones_removed(self):
        prydwen = self.load("host_vars/prydwen.yml")
        text = (ROOT / "host_vars/prydwen.yml").read_text()
        finds = {s["find"].get("name") for s in prydwen["prydwen_uci_sections"] if isinstance(s.get("find"), dict)}
        for name in ("Allow-Edge", "Allow-Edge-QUIC", "Allow-NAT64-Edge", "Allow-NAT64-Edge-QUIC",
                     "DNAT-Edge-http", "DNAT-Edge-https", "DNAT-Edge-quic", "DNAT-Edge-webrtc"):
            self.assertIn(name, finds)
        absent = {s["find"].get("name") for s in prydwen["prydwen_uci_absent_sections"] if isinstance(s.get("find"), dict)}
        for old in ("Allow-BunkerWeb", "Allow-BunkerWeb-QUIC", "Allow-NAT64-BunkerWeb", "Allow-NAT64-BunkerWeb-QUIC",
                    "DNAT-BunkerWeb-http", "DNAT-BunkerWeb-https", "DNAT-BunkerWeb-quic", "DNAT-BunkerWeb-webrtc",
                    "bunkerweb"):
            self.assertIn(old, absent)
            self.assertNotIn(old, finds)
        self.assertIn("@.hostname='edge'", text)

    def test_inventory_and_origins_use_the_new_name(self):
        inv = (ROOT / "inventory").read_text()
        self.assertRegex(inv, r"(?m)^edge ansible_host=fd5a:715f:1edc:a706::2b$")
        self.assertNotIn("bunkerweb", inv)
        for role in ("matrix", "hermes", "seafile", "dav", "hass"):
            tpl = (ROOT / f"roles/tenant/{role}/templates/site.nix.j2").read_text()
            self.assertIn("hostvars['edge'].ansible_host", tpl, role)


@unittest.skipUnless(NIX, "nix not installed")
class NixosConfig(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = stage()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.attr = f"path:{cls.tmp.name}#nixosConfigurations.edge.config"
        probe = cls.run_nix("eval", "--json", f"{cls.attr}.services.envoy.enable")
        if probe.returncode != 0:
            raise unittest.SkipTest("cannot evaluate the flake (inputs not fetchable): " + probe.stderr[-300:])
        cls.envoy = cls.eval("services.envoy.settings")
        cls.listeners = {l["name"]: l for l in cls.envoy["static_resources"]["listeners"]}
        cls.clusters = {c["name"]: c for c in cls.envoy["static_resources"]["clusters"]}

    @staticmethod
    def run_nix(*args):
        return subprocess.run([NIX, *args, *FLAKE_ARGS], capture_output=True, text=True, timeout=1200)

    @classmethod
    def eval(cls, path, attr=None):
        r = cls.run_nix("eval", "--json", f"{attr or cls.attr}.{path}")
        if r.returncode != 0:
            raise AssertionError(r.stderr)
        return json.loads(r.stdout)

    def test_no_docker_and_no_inbound_ssh(self):
        self.assertFalse(self.eval("virtualisation.docker.enable"))
        self.assertFalse(self.eval("services.openssh.enable"))

    def test_firewall_opens_only_the_edge_ports(self):
        self.assertTrue(self.eval("networking.nftables.enable"))
        self.assertEqual(sorted(self.eval("networking.firewall.allowedTCPPorts")), [443, 8555])
        self.assertEqual(self.eval("networking.firewall.allowedUDPPorts"), [443])
        self.assertEqual(set(self.listeners), {"https_tcp", "https_quic", "webrtc_relay"})

    def test_tcp_chains_one_per_site_and_421_otherwise(self):
        chains = self.listeners["https_tcp"]["filter_chains"]
        self.assertEqual(sorted(c["filter_chain_match"]["server_names"][0] for c in chains), sorted(HOSTS.values()))
        self.assertNotIn("default_filter_chain", self.listeners["https_tcp"])  # unknown SNI: no handshake
        for c in chains:
            sni = c["filter_chain_match"]["server_names"][0]
            vhosts = hcm(c)["route_config"]["virtual_hosts"]
            self.assertEqual([v["domains"] for v in vhosts], [[sni, f"{sni}:443"], ["*"]])
            self.assertEqual(vhosts[-1]["routes"][0]["direct_response"]["status"], 421)
            # WebSockets over HTTP/2 (RFC 8441 extended CONNECT).
            self.assertEqual(hcm(c)["http2_protocol_options"], {"allow_connect": True})

    def test_http2_only_sites_refuse_http1_at_the_handshake(self):
        h2_only = {"dav", "seafile"}
        for c in self.listeners["https_tcp"]["filter_chains"]:
            site = next(k for k, v in HOSTS.items() if v == c["filter_chain_match"]["server_names"][0])
            tls = c["transport_socket"]["typed_config"]["common_tls_context"]
            if site in h2_only:
                self.assertEqual(c["filter_chain_match"].get("application_protocols"), ["h2"], site)
                self.assertEqual(tls["alpn_protocols"], ["h2"], site)
                self.assertEqual(hcm(c)["codec_type"], "HTTP2", site)
            else:
                self.assertNotIn("application_protocols", c["filter_chain_match"], site)
                self.assertEqual(tls["alpn_protocols"], ["h2", "http/1.1"], site)
                self.assertEqual(hcm(c)["codec_type"], "AUTO", site)
        # Still no catch-all chain a refused client could fall into.
        self.assertTrue(all(c["filter_chain_match"].get("server_names") for c in self.listeners["https_tcp"]["filter_chains"]))

    def test_node_identity_for_sds(self):
        # envoy refuses SDS without it: "node 'id' and 'cluster' are required".
        self.assertEqual(self.envoy["node"], {"id": "edge", "cluster": "edge"})

    def test_tls13_and_hybrid_post_quantum_everywhere(self):
        tcp = [c["transport_socket"]["typed_config"]["common_tls_context"] for c in self.listeners["https_tcp"]["filter_chains"]]
        (quic_chain,) = self.listeners["https_quic"]["filter_chains"]
        quic = quic_chain["transport_socket"]["typed_config"]["downstream_tls_context"]["common_tls_context"]
        for ctx in tcp + [quic]:
            self.assertEqual(ctx["tls_params"]["tls_minimum_protocol_version"], "TLSv1_3")
            self.assertEqual(ctx["tls_params"]["ecdh_curves"], ["X25519MLKEM768", "P-384"])
            (sds,) = ctx["tls_certificate_sds_secret_configs"]
            self.assertEqual(sds["name"], "wildcard")
            self.assertTrue(sds["sds_config"]["path_config_source"]["path"].startswith("/nix/store/"))
        self.assertEqual(quic["alpn_protocols"], ["h3"])

    def test_http3_listener_serves_every_site(self):
        l = self.listeners["https_quic"]
        self.assertEqual(l["address"]["socket_address"]["protocol"], "UDP")
        self.assertIn("quic_options", l["udp_listener_config"])
        manager = hcm(l["filter_chains"][0])
        self.assertEqual(manager["codec_type"], "HTTP3")
        # WebSockets over HTTP/3 (RFC 9220 extended CONNECT).
        self.assertEqual(manager["http3_protocol_options"], {"allow_extended_connect": True})
        self.assertNotIn("http2_protocol_options", manager)
        domains = [v["domains"][0] for v in manager["route_config"]["virtual_hosts"]]
        self.assertEqual(sorted(domains[:-1]), sorted(HOSTS.values()))
        self.assertEqual(domains[-1], "*")

    def test_real_client_address_and_access_log(self):
        for name in ("https_tcp", "https_quic"):
            for c in self.listeners[name]["filter_chains"]:
                m = hcm(c)
                self.assertTrue(m["use_remote_address"])
                self.assertEqual(m["xff_num_trusted_hops"], 0)
                (log,) = m["access_log"]
                fmt = log["typed_config"]["log_format"]["text_format_source"]["inline_string"]
                # nginx "combined", which crowdsecurity/nginx-logs parses.
                self.assertTrue(fmt.startswith("%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT% - - [%START_TIME("))
                self.assertEqual(log["typed_config"]["path"], "/var/log/envoy/access.log")

    def test_upstreams(self):
        self.assertEqual({n: endpoint(c) for n, c in self.clusters.items()}, UPSTREAMS)
        self.assertIn("http2_protocol_options", json.dumps(self.clusters["crowdsec_bouncer"]))
        relay = self.listeners["webrtc_relay"]
        self.assertEqual(relay["address"]["socket_address"]["port_value"], 8555)
        proxy = relay["filter_chains"][0]["filters"][0]["typed_config"]
        self.assertEqual((proxy["cluster"], proxy["idle_timeout"]), ("frigate_webrtc", "3600s"))

    def vhost(self, site):
        for c in self.listeners["https_tcp"]["filter_chains"]:
            if c["filter_chain_match"]["server_names"] == [HOSTS[site]]:
                return hcm(c)["route_config"]["virtual_hosts"][0]
        raise KeyError(site)

    def test_ext_authz_fails_closed_and_skips_seafile_transfers(self):
        manager = hcm(self.listeners["https_tcp"]["filter_chains"][0])
        names = [f["name"] for f in manager["http_filters"]]
        self.assertEqual(names, [
            "envoy.filters.http.local_ratelimit",
            "envoy.filters.http.cors",
            "envoy.filters.http.lua",
            "envoy.filters.http.ext_authz",
            "websocket_key",
            "envoy.filters.http.router",
        ])
        authz = http_filter(manager, "envoy.filters.http.ext_authz")
        self.assertFalse(authz["failure_mode_allow"])
        self.assertEqual(authz["grpc_service"]["envoy_grpc"]["cluster_name"], "crowdsec_bouncer")
        self.assertTrue(authz["with_request_body"]["allow_partial_message"])
        seafhttp = next(r for r in self.vhost("seafile")["routes"] if r["match"].get("prefix") == "/seafhttp")
        self.assertTrue(seafhttp["typed_per_filter_config"]["envoy.filters.http.ext_authz"]["disabled"])
        backup = next(r for r in self.vhost("hass")["routes"] if r["match"].get("prefix") == "/api/backup/upload")
        per = backup["typed_per_filter_config"]["envoy.filters.http.ext_authz"]
        self.assertTrue(per["check_settings"]["disable_request_body_buffering"])

    def test_methods_timeouts_and_websockets(self):
        def main_route(site):
            return [r for r in self.vhost(site)["routes"] if r["match"].get("prefix") == "/"]

        for site in HOSTS:
            allowed, fallback = main_route(site)
            self.assertEqual(fallback["direct_response"]["status"], 405, site)
            self.assertEqual(allowed["route"]["timeout"], "0s", site)  # idle timeout only
        regex = main_route("dav")[0]["match"]["headers"][0]["string_match"]["safe_regex"]["regex"]
        for m in ("PROPFIND", "REPORT", "MKCALENDAR"):
            self.assertIn(m, regex)
        self.assertNotIn("PATCH", main_route("matrix")[0]["match"]["headers"][0]["string_match"]["safe_regex"]["regex"])
        timeouts = {s: main_route(s)[0]["route"]["idle_timeout"] for s in HOSTS}
        self.assertEqual(timeouts, {"matrix": "120s", "hermes": "3600s", "seafile": "1200s", "dav": "60s", "hass": "3600s"})
        for site in ("matrix", "seafile", "dav"):
            self.assertEqual(main_route(site)[0]["route"]["upgrade_configs"], [{"upgrade_type": "websocket", "enabled": False}])
        for site in ("hermes", "hass"):
            self.assertNotIn("upgrade_configs", main_route(site)[0]["route"])
        self.assertEqual(self.vhost("seafile")["request_headers_to_remove"], ["x-forwarded-protocol"])

    def test_rate_limits_and_body_limits(self):
        def per_ip(cfg):
            (d,) = cfg["descriptors"]
            self.assertEqual(d["entries"], [{"key": "remote_address"}])
            return d["token_bucket"]["tokens_per_fill"]

        rates = {s: per_ip(self.vhost(s)["typed_per_filter_config"]["envoy.filters.http.local_ratelimit"]) for s in HOSTS}
        self.assertEqual(rates, {"matrix": 20, "hermes": 20, "seafile": 200, "dav": 30, "hass": 50})
        webhook = next(r for r in self.vhost("hass")["routes"] if r["match"].get("prefix") == "/api/webhook/")
        self.assertEqual(per_ip(webhook["typed_per_filter_config"]["envoy.filters.http.local_ratelimit"]), 200)
        # HA's frontend files: the service worker precaches ~1,200 at once.
        for prefix in ("/frontend_latest/", "/frontend_es5/", "/static/", "/local/"):
            route = next(r for r in self.vhost("hass")["routes"] if r["match"].get("prefix") == prefix)
            self.assertEqual(per_ip(route["typed_per_filter_config"]["envoy.filters.http.local_ratelimit"]), 1000, prefix)
            self.assertEqual(route["route"]["cluster"], "origin_hass")
        lua = http_filter(hcm(self.listeners["https_tcp"]["filter_chains"][0]), "envoy.filters.http.lua")
        limits = {k: int(re.search(r"length > (\d+)", v["inline_string"]).group(1)) for k, v in lua["source_codes"].items()}
        mib = 1024 * 1024
        self.assertEqual(limits, {"maxbody_matrix": 20 * mib, "maxbody_hermes": 20 * mib,
                                  "maxbody_dav": 50 * mib, "maxbody_hass": 1024 * mib})
        for k, v in lua["source_codes"].items():
            # A missing Content-Length must not reach tonumber() as "no value" (a Lua error).
            self.assertIn('get("content-length") or "")', v["inline_string"], k)
        self.assertTrue(self.vhost("seafile")["typed_per_filter_config"]["envoy.filters.http.lua"]["disabled"])

    def test_websocket_key_for_http2_and_http3_upgrades(self):
        quic = hcm(self.listeners["https_quic"]["filter_chains"][0])
        for manager in [hcm(c) for c in self.listeners["https_tcp"]["filter_chains"]] + [quic]:
            self.assertEqual([f["name"] for f in manager["http_filters"]][-2:], ["websocket_key", "envoy.filters.http.router"])
        lua = http_filter(quic, "websocket_key")["default_source_code"]["inline_string"]
        key = re.search(r'local KEY = "([^"]+)"', lua).group(1)
        accept = re.search(r'local ACCEPT = "([^"]+)"', lua).group(1)
        self.assertEqual(len(base64.b64decode(key, validate=True)), 16)  # RFC 6455: 16 bytes
        guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.assertEqual(accept, base64.b64encode(hashlib.sha1((key + guid).encode()).digest()).decode())
        # A missing header must not reach a comparison or tonumber() as "no value".
        self.assertIn('headers:get("sec-websocket-key") == nil', lua)

    def test_cors_only_for_obsidian_on_seafile(self):
        for site in HOSTS:
            cfg = self.vhost(site)["typed_per_filter_config"]
            if site != "seafile":
                self.assertNotIn("envoy.filters.http.cors", cfg, site)
                continue
            cors = cfg["envoy.filters.http.cors"]
            self.assertEqual(cors["allow_origin_string_match"], [{"exact": "http://localhost"}])
            self.assertFalse(cors["allow_credentials"])
            headers = [h.strip() for h in cors["allow_headers"].split(",")]
            self.assertEqual(sorted(headers), ["authorization", "content-type", "seafile-repo-token", "x-seafile-otp"])
            self.assertIn("PUT", cors["allow_methods"])

    def test_security_headers(self):
        def headers(site):
            return {h["header"]["key"]: h["header"]["value"] for h in self.vhost(site)["response_headers_to_add"]}

        hass = dict(p.split("=", 1) for p in headers("hass")["permissions-policy"].split(", "))
        for f in ("autoplay", "fullscreen", "media-playback-while-not-visible", "microphone", "picture-in-picture"):
            self.assertEqual(hass[f], "(self)", f)
        for f in ("camera", "geolocation", "usb", "payment"):
            self.assertEqual(hass[f], "()", f)
        matrix = dict(p.split("=", 1) for p in headers("matrix")["permissions-policy"].split(", "))
        self.assertEqual(set(matrix.values()), {"()"})
        self.assertEqual(set(matrix), set(hass))
        self.assertIn("max-age=", headers("seafile")["strict-transport-security"])
        self.assertEqual(headers("dav")["alt-svc"], 'h3=":443"; ma=86400')

    def test_wildcard_dns01_certificate(self):
        cert = 'security.acme.certs."us-wildcard"'
        self.assertEqual(self.eval(f"{cert}.domain"), "*.us.example.org")
        self.assertEqual(self.eval(f"{cert}.dnsProvider"), "cloudflare")
        self.assertEqual(self.eval(f"{cert}.keyType"), "rsa4096")
        # IPv6-only guest: an IPv4 resolver literal is unreachable and lego fails the SOA lookup.
        self.assertTrue(self.eval(f"{cert}.dnsResolver").startswith("[2606:4700:4700::"))
        self.assertEqual(self.eval(f"{cert}.group"), "envoy")
        self.assertEqual(self.eval(f"{cert}.credentialFiles"),
                         {"CF_DNS_API_TOKEN_FILE": "/var/lib/edge/secrets/cloudflare-token"})
        post = self.eval(f"{cert}.postRun")
        self.assertIn("mv -f .envoy-reload.tmp .envoy-reload", post)
        # Runs as root; a root-owned marker breaks the next order's chmod as acme.
        self.assertLess(post.index("chown --reference=fullchain.pem"), post.index("mv -f"))
        self.assertEqual(
            self.eval('systemd.services."acme-order-renew-us-wildcard".unitConfig.ConditionPathExists'),
            "/var/lib/edge/secrets/cloudflare-token",
        )
        self.assertIn("acme-us-wildcard.service", self.eval("systemd.services.envoy.after"))

    def test_crowdsec(self):
        hub = self.eval("services.crowdsec.hub")
        self.assertEqual(hub["collections"], [
            "crowdsecurity/linux",
            "crowdsecurity/nginx",
            "crowdsecurity/appsec-virtual-patching",
            "crowdsecurity/crs-4.31",
        ])
        settings = "services.crowdsec.settings"
        log, appsec = self.eval(f"{settings}.acquisitions")
        self.assertEqual((log["source"], log["filenames"], log["labels"]), ("file", ["/var/log/envoy/access.log"], {"type": "nginx"}))
        self.assertEqual(appsec["listen_addr"], "127.0.0.1:7422")
        self.assertEqual(appsec["appsec_configs"], ["crowdsecurity/virtual-patching", "crowdsecurity/crs-4.31"])
        self.assertIn("crowdsecurity/crowdsec-appsec-outofband", self.eval(f"{settings}.simulation.exclusions"))
        self.assertIn("envoy", self.eval("services.crowdsec.extraGroups"))
        (bad,) = self.eval(f"{settings}.scenarios")
        self.assertIn("['400', '405']", bad["filter"])
        # crowdsec-setup can only write inside data_dir (it failed with a read-only file
        # system one level up).
        data_dir = self.eval(f"{settings}.config.config_paths.data_dir")
        capi = self.eval(f"{settings}.config.api.server.online_client.credentials_path")
        self.assertTrue(capi.startswith(data_dir + "/"), capi)
        self.assertEqual(self.eval("services.envoy.package.pname"), "envoy-bin")
        self.assertEqual(self.eval("services.crowdsec-firewall-bouncer.settings.mode"), "nftables")
        env = self.eval("systemd.services.envoy-bouncer.environment")
        self.assertEqual(env["ENVOY_BOUNCER_SERVER_GRPCPORT"], "8090")
        self.assertEqual(env["ENVOY_BOUNCER_WAF_APPSECURL"], "http://127.0.0.1:7422")
        self.assertNotIn("ENVOY_BOUNCER_BOUNCER_APIKEY", env)  # only through the generated env file

    def test_staging_and_inband_crs(self):
        site = SITE.replace("httpsOnly = true;", "httpsOnly = false;").replace(
            "appsecCrsInband = false;", "appsecCrsInband = true;")
        with stage(site) as d:
            attr = f"path:{d}#nixosConfigurations.edge.config"
            listeners = [l["name"] for l in self.eval("services.envoy.settings.static_resources.listeners", attr)]
            self.assertIn("http_redirect", listeners)
            self.assertIn(80, self.eval("networking.firewall.allowedTCPPorts", attr))
            self.assertIn("crowdsecurity/crs-4.31-inband", self.eval("services.crowdsec.hub.collections", attr))
            self.assertNotIn("crowdsecurity/crowdsec-appsec-outofband",
                             self.eval("services.crowdsec.settings.simulation.exclusions", attr))

    @unittest.skipUnless(os.environ.get("EDGE_ENVOY_VALIDATE") and shutil.which("openssl"),
                         "set EDGE_ENVOY_VALIDATE=1 (and have openssl) to run envoy --mode validate")
    def test_envoy_accepts_the_config(self):
        pkg = self.run_nix("build", "--no-link", "--print-out-paths", f"{self.attr}.services.envoy.package")
        self.assertEqual(pkg.returncode, 0, pkg.stderr[-2000:])
        envoy = Path(pkg.stdout.strip().splitlines()[-1]) / "bin/envoy"
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                            "-subj", "/CN=*.us.example.org", "-keyout", f"{d}/key.pem", "-out", f"{d}/fullchain.pem"],
                           check=True, capture_output=True)
            Path(d, "sds.json").write_text(json.dumps({"resources": [{
                "@type": "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret",
                "name": "wildcard",
                "tls_certificate": {"certificate_chain": {"filename": f"{d}/fullchain.pem"},
                                    "private_key": {"filename": f"{d}/key.pem"},
                                    "watched_directory": {"path": d}},
            }]}))
            config = json.dumps(self.envoy)
            sds = self.listeners["https_tcp"]["filter_chains"][0]["transport_socket"]["typed_config"][
                "common_tls_context"]["tls_certificate_sds_secret_configs"][0]["sds_config"]["path_config_source"]["path"]
            Path(d, "envoy.json").write_text(config.replace(sds, f"{d}/sds.json").replace("/var/log/envoy/", f"{d}/"))
            r = subprocess.run([str(envoy), "--mode", "validate", "-c", f"{d}/envoy.json", "--log-level", "warn"],
                               capture_output=True, text=True, timeout=120)
            self.assertEqual(r.returncode, 0, r.stdout[-3000:] + r.stderr[-3000:])

    @unittest.skipUnless(os.environ.get("EDGE_NIX_BUILD"), "set EDGE_NIX_BUILD=1 to build the closure")
    def test_system_closure_builds(self):
        r = self.run_nix("build", "--no-link", f"{self.attr}.system.build.toplevel")
        self.assertEqual(r.returncode, 0, r.stderr[-2000:])


if __name__ == "__main__":
    unittest.main()
