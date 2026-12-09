# Jellyfin (`jellyfin`)

Jellyfin media server on LXC 103 on the backend, **internal only**: no public hostname, no
BunkerWeb edge, no WAN opening. Clients on the home LANs reach it directly over the router's
`internal -> backend` forwarding; the guest VLAN reaches only its 8096/tcp, through the router
rule `rule_jellyfin_guest` (`Allow-Jellyfin-Guest`, host_vars/prydwen.yml). Discovery
(7359/udp broadcast) stays within the backend VLAN, so other VLANs enter the address by hand.

| | |
|---|---|
| vmid / hostname | 103 / `jellyfin` (unprivileged, `nesting=1`); Nextcloud's old vmid |
| backend address | `fd5a:715f:1edc:a703::23` + `192.168.3.23` (leases `host_jellyfin`/`_v4`, pinned DUID/IAID and MAC) |
| Guest OS | NixOS; `docker.io/jellyfin/jellyfin:<jellyfin_version>@<jellyfin_image_digest>` under `virtualisation.oci-containers`, `--network=host` |
| Origin | plain HTTP :8096 and autodiscovery 7359/udp, admitted from the home LANs only (nixos-fw); guest VLAN on 8096 via the router rule |
| Auth | Jellyfin's own users, created by its setup wizard; no secrets in this repo |
| Library | `frontpanel-dataset/Jellyfin` on the pool → `/mnt/jellyfin` (mp0) → `/media` read-only in the container; mode 2775, browsable from nas's `[frontpanel-dataset]` SMB share as `\\nas\frontpanel-dataset\Jellyfin` |
| State | `/var/lib/jellyfin/{config,cache}` on the rootfs (SSD) |
| iGPU | `/dev/dri/renderD128` via `dev0` (gid 303, NixOS's `render`), shared with frigate and immich |

Open it at `http://192.168.3.23:8096` or `http://[fd5a:715f:1edc:a703::23]:8096`.

## Layout

Same architecture as `roles/tenant/hass`: the flake in `files/nixos/` *is* the image,
`tasks/build_template.yml` builds it on the workstation, `tasks/nixos.yml` runs
`nixos-rebuild switch` in the guest. `site.nix` (rendered, gitignored) holds the LAN ranges,
the extra UDP ports, the render gid and the image pin.

- **uid 1000 passthrough**: the container runs as `1000:1000`, which the CT idmaps onto the
  host's `diwangs`, the owner of `frontpanel-dataset/Jellyfin`. Files put there over SMB (nas)
  are readable without loosening their modes. The mount is read-only in the container, so
  Jellyfin keeps metadata and artwork in `/config` rather than writing next to the media.
- **IPv6**: Jellyfin listens on IPv4 only by default. `tasks/stack.yml` seeds
  `config/network.xml` with `EnableIPv6` on (or flips it on if the dashboard turned it off)
  and restarts the container; other network settings stay with the dashboard.
- **Hardware transcoding**: the official image ships jellyfin-ffmpeg with Intel's iHD driver.
  Proxmox creates the render node with gid 303, `users.groups.render.gid` pins the same gid
  in the guest, and the container gets `--group-add=303`. `jellyfin_render_gid` (vars) and
  `dev0` (host_vars) must agree; `tasks/validate.yml` and the tests check this.

## First run

The container starts as soon as the guest is configured, and an empty `/config` opens the
setup wizard, which creates the admin account. Finish it right after the first deploy; until
then, anyone on the home LANs could claim the server.

1. Create the admin user. Libraries, one per content type (a mixed library matches
   metadata poorly and its type can't be changed later):
   - **Movies** → `/media/Movies`, **Shows** → `/media/Shows` (folders `Movies/` and `Shows/` in
     the share, `diwangs 2775`).
   - Turn **off** "Save artwork into media folders" and the NFO metadata saver: `/media` is
     read-only, so metadata lives in `/config`.
2. Dashboard → Playback → Transcoding: choose **Intel QuickSync (QSV)** (or VA-API), device
   `/dev/dri/renderD128`. Enable the codecs the UHD 630 decodes (H.264, HEVC 8/10-bit,
   VP9) and hardware encoding.
3. Dashboard → Libraries: turn off **real-time monitoring**. inotify on the pool keeps
   the disks from spinning down; the scheduled library scan picks up new files instead.
   After adding files over SMB, run **Dashboard → Scheduled Tasks → Scan Media Library** (▶)
   rather than waiting up to 12 h. "Refresh metadata" only re-reads items already in the
   library; it does not find new files.

## Upgrading

Bump `jellyfin_version` and `jellyfin_image_digest` together (defaults/main.yml), then run
`ansible-playbook playbooks/configure.yml --limit jellyfin`. A newer server migrates its
database on first start and can't be downgraded, so copy `/var/lib/jellyfin/config` aside first.

## Restoring

`/var/lib/jellyfin/config` is the only state; `cache/` is regenerable, and the library is
on the pool. On a rebuilt CT103: `pct exec 103 -- systemctl stop docker-jellyfin`, copy
the saved `config/` back owned by `1000:1000`, then rerun `configure.yml --limit jellyfin`.

## History

CT103 was Nextcloud, already shut down and not managed by Ansible. Before this role
existed, it was retired by hand on sentinel-lp (Dec 2026): `vzdump 103` (with a tarball of
`/home/diwangs/nextcloud`, both in `frontpanel-dataset/Backup/nextcloud-ct103/` with
`SHA256SUMS`), `pct destroy 103 --purge`,
removal of nas's `mp1` bind mount of `/home/diwangs/nextcloud`
(`pct set 100 --delete mp1`, since reconcile never deletes config lines), and removal of that
directory. The router's `host_nextcloud` lease was replaced by `host_jellyfin` at the same
hostid.

## Verify

- `pct exec 103 -- curl -fsS http://localhost:8096/health` prints `Healthy`.
- `pct exec 103 -- docker exec jellyfin /usr/lib/jellyfin-ffmpeg/vainfo` lists the iHD driver.
- A transcoding playback shows a hardware codec in Dashboard → Activity.
