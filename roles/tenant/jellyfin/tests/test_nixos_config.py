"""Nix evaluation checks of the jellyfin NixOS configuration.

Run from the repo root: python3 -m unittest discover -s roles/tenant/jellyfin/tests

Evaluates (does not build) the flake the same way build_template.yml and the in-guest
`nixos-rebuild` do — a `path:` copy of files/nixos with a rendered site.nix beside it
and the committed flake.lock, with --no-update-lock-file — and asserts on the resulting
option values. Skipped when `nix` is missing or the locked inputs cannot be fetched.
"""

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROLE = Path(__file__).resolve().parents[1]
REPO = ROLE.parents[2]
NIX_DIR = ROLE / "files/nixos"
NIX = shutil.which("nix")

IMAGE = "docker.io/jellyfin/jellyfin:12.4@sha256:" + "0" * 64
SITE = """{
  lanPrefix = "fd5a:715f:1edc:a700::/56";
  lanPrefix4 = "192.168.0.0/16";
  image = "%s";
  extraUdpPorts = [ 7359 ];
  renderGid = 303;
}
""" % IMAGE
FLAKE_ARGS = ["--no-update-lock-file", "--extra-experimental-features", "nix-command flakes"]


def stage():
    tmp = tempfile.TemporaryDirectory()
    shutil.copytree(NIX_DIR, tmp.name, dirs_exist_ok=True)
    (Path(tmp.name) / "site.nix").write_text(SITE)
    return tmp


def role_var(name):
    text = (ROLE / "vars/main.yml").read_text()
    return re.search(rf"^{name}: (\S+)$", text, re.M).group(1)


class Wiring(unittest.TestCase):
    """Static checks that need no nix: the values spread across files agree."""

    def test_dev0_uses_the_render_gid(self):
        host_vars = (REPO / "host_vars/jellyfin.yml").read_text()
        self.assertIn(f"/dev/dri/renderD128,gid={role_var('jellyfin_render_gid')}", host_vars)

    def test_media_mount_matches(self):
        host_vars = (REPO / "host_vars/jellyfin.yml").read_text()
        self.assertIn(f",mp={role_var('jellyfin_media_dir')}", host_vars)


@unittest.skipUnless(NIX, "nix not installed")
class NixosConfig(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = stage()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.attr = f"path:{cls.tmp.name}#nixosConfigurations.jellyfin.config"
        probe = cls.run_nix("eval", "--json", f"{cls.attr}.virtualisation.oci-containers.backend")
        if probe.returncode != 0:
            raise unittest.SkipTest("cannot evaluate the flake (inputs not fetchable): " + probe.stderr[-300:])
        cls.container = cls.eval("virtualisation.oci-containers.containers.jellyfin")

    @staticmethod
    def run_nix(*args):
        return subprocess.run([NIX, *args, *FLAKE_ARGS], capture_output=True, text=True, timeout=1200)

    @classmethod
    def eval(cls, option):
        r = cls.run_nix("eval", "--json", f"{cls.attr}.{option}")
        assert r.returncode == 0, r.stderr
        return json.loads(r.stdout)

    def test_pinned_image(self):
        self.assertEqual(self.container["image"], IMAGE)

    def test_host_network_not_privileged(self):
        opts = self.container["extraOptions"]
        self.assertIn("--network=host", opts)
        self.assertFalse(any(o.startswith("--privileged") for o in opts))
        self.assertEqual(self.container["ports"], [])

    def test_runs_as_the_mapped_user(self):
        self.assertEqual(self.container["user"], "1000:1000")

    def test_render_node_and_group(self):
        opts = self.container["extraOptions"]
        self.assertIn("--device=/dev/dri/renderD128:/dev/dri/renderD128", opts)
        self.assertIn("--group-add=303", opts)
        self.assertEqual(self.eval("users.groups.render.gid"), 303)

    def test_volumes(self):
        self.assertEqual(
            self.container["volumes"],
            [
                role_var("jellyfin_config_dir") + ":/config",
                role_var("jellyfin_cache_dir") + ":/cache",
                role_var("jellyfin_media_dir") + ":/media:ro",
            ],
        )

    def test_state_dirs_created_for_the_container_user(self):
        rules = self.eval("systemd.tmpfiles.rules")
        self.assertIn(f"d {role_var('jellyfin_config_dir')} 0700 1000 1000 -", rules)
        self.assertIn(f"d {role_var('jellyfin_cache_dir')} 0700 1000 1000 -", rules)

    def test_no_credentials_in_the_container_definition(self):
        self.assertFalse(self.container.get("environmentFiles"))
        self.assertEqual(set(self.container["environment"]), {"TZ"})

    def test_open_to_the_lan_only(self):
        fw = self.eval("networking.firewall.extraCommands")
        self.assertIn("ip6tables -A nixos-fw -p tcp --dport 8096 -s fd5a:715f:1edc:a700::/56", fw)
        self.assertIn("iptables -A nixos-fw -p tcp --dport 8096 -s 192.168.0.0/16", fw)
        self.assertIn("-p udp --dport 7359 -s fd5a:715f:1edc:a700::/56", fw)
        self.assertIn("-p udp --dport 7359 -s 192.168.0.0/16", fw)
        # Nothing reachable by the edge (dmz) or opened unconditionally.
        self.assertNotIn("a706", fw)
        self.assertEqual(self.eval("networking.firewall.allowedTCPPorts"), [])

    def test_pinned_dhcp_identity(self):
        net = 'systemd.network.networks."10-eth3"'
        v6 = self.eval(f"{net}.dhcpV6Config")
        self.assertEqual(v6["DUIDRawData"], "00:00:ab:11:6a:65:6c:6c:79:66:00:67")
        self.assertEqual(v6["IAID"], 0x6A656C6C)
        self.assertEqual(self.eval(f"{net}.dhcpV4Config")["ClientIdentifier"], "mac")
        self.assertEqual(self.eval(f"{net}.networkConfig")["DHCP"], "yes")


if __name__ == "__main__":
    unittest.main()
