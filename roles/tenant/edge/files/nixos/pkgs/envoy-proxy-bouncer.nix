# CrowdSec remediation component for Envoy's ext_authz filter: checks every request
# against the local API's decisions and forwards it to the AppSec (WAF) component.
# Not in nixpkgs. Pinned to a release tag; bump `version`, then refresh `hash` and
# `vendorHash` (set them to lib.fakeHash and copy what the build reports).
{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:

buildGoModule rec {
  pname = "envoy-proxy-bouncer";
  version = "0.8.5";

  src = fetchFromGitHub {
    owner = "kdwils";
    repo = "envoy-proxy-bouncer";
    tag = "v${version}";
    hash = "sha256-aIlx2HcQmpQfDmhwVWBq7ncusXpiAD3SkyKjkeFZgcE=";
  };

  vendorHash = "sha256-P8fRVcH92z7r0pQsOnUG/8hbhdcEYdZD2VOC5BRB70s=";

  env.CGO_ENABLED = "0";
  subPackages = [ "." ];
  ldflags = [
    "-s"
    "-w"
  ];

  # The test suite includes integration tests that expect a running CrowdSec.
  doCheck = false;

  meta = {
    description = "CrowdSec bouncer for Envoy's external authorization filter";
    homepage = "https://github.com/kdwils/envoy-proxy-bouncer";
    license = lib.licenses.mit;
    mainProgram = "envoy-proxy-bouncer";
  };
}
