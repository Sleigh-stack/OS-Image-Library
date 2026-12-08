# Compatibility and source reference

Details behind `Scripts\manifest.json`. Versions below are what the resolvers
returned when this project was assembled on 2026-12-05; the scripts re-resolve
versions at run time, so they move forward without edits.

## 1. Managed images

| ID | Resolved release (2026-12-05) | Resolver | Official checksum source | Persistence |
| --- | --- | --- | --- | --- |
| `ubuntu-desktop` | Ubuntu 26.04.1 LTS desktop amd64 | `sums-index` → `releases.ubuntu.com/26.04/SHA256SUMS` | same SHA256SUMS (SHA-256) | `casper-rw` |
| `fedora-workstation` | Fedora Workstation 45 (Live 45-1.4, x86_64) | `fedora-json` → `fedoraproject.org/releases.json` | `sha256` field in that JSON | not supported |
| `garuda-linux` | Garuda Linux KDE Dr460nized 261205 (x86_64 live) | `listing-sidecar` → `iso.builds.garudalinux.org/iso/garuda/dr460nized/` | `.iso.sha256` beside the ISO (SHA-256) | not supported |
| `linuxmint-cinnamon` | Linux Mint 22.3 Cinnamon 64-bit | `listing-sums` → `mirrors.kernel.org/linuxmint/stable/` + `sha256sum.txt` | same `sha256sum.txt` (SHA-256) | `casper-rw` |
| `nixos-graphical` | NixOS 26.11 graphical x86_64 | `sidecar` → `channels.nixos.org/nixos-26.11/latest-nixos-graphical-x86_64-linux.iso` | `.iso.sha256` sidecar (SHA-256) | not supported |
| `mx-linux-xfce` | MX 25.3 Xfce x64 | `sf-rss` → SourceForge `/Final/Xfce` feed | per-ISO `.sha256` on SourceForge (SHA-256) | `MX-Persist` |
| `puppy-linux` | TrixiePup64 Wayland 2606 | `sf-rss` → SourceForge `pb-gh-releases` feed | `SHA512checksums.txt` (SHA-512) | not supported |
| `systemrescue` | SystemRescue 13.02 amd64 | `sidecar` → fastly-cdn mirror | `.iso.sha256` (SHA-256) | not supported |
| `memtest86plus` | MemTest86+ 9.00 x86_64 (ZIP) | `zip-sums` → `memtest.org/download/v9.00/sha256sum.txt` | SHA-256 of the ZIP; ISO extracted from it | not applicable |
| `gparted-live` | GParted Live 1.8.1-6 amd64 | `gparted-checksums` → `CHECKSUMS.TXT` | SHA256SUMS section of that file | not supported |

Every resolver reads a file the upstream project publishes for machines. Nothing
is scraped from HTML except the Mint release-directory listing
(`mirrors.kernel.org/linuxmint/stable/`, a plain Apache index).

## 2. Why some entries have no persistence

Ventoy's persistence plugin supports a tested list of distributions
(`ventoy.net/en/plugin_persistence.html`). It works by passing the persistence
data file to the live boot; distributions that rebuild their initramfs expect a
specific filesystem label:

| Distribution | Label | Status here |
| --- | --- | --- |
| Ubuntu, Linux Mint | `casper-rw` | supported, documented |
| MX Linux | `MX-Persist` | supported, documented |
| Kali Linux, Parrot Security | `persistence` | supported, but also needs a `persistence.conf` containing `/ union` inside the `.dat`; both are manual lab images |
| BlackArch | `vtoycow` | same as Arch family; manual lab image |
| Fedora, NixOS, Puppy, CAINE, SystemRescue, GParted | — | no Ventoy persistence support, so live only |
| Garuda Linux | — | Arch-family, but Garuda is not on Ventoy's tested persistence list and Garuda users report the plugin does not take effect; booted live only |

`ventoy.json` ships without a `persistence` block because a block pointing at a
missing backend would only add a boot-time prompt. The exact snippet to add is in
`README.md` section 7.

## 3. Required checksums

Every managed image is verified before it is kept, and `Checksums\<id>.sha256`
(or `.sha512` for Puppy) records what was verified, including the source URL and
the resolution time. `verify.ps1` recomputes the hash and compares.

Persistence `.dat` files are not checksummed; they are created by you.

## 4. Windows PowerShell 5.1

The scripts target 5.1 specifically:

- `#Requires -Version 5.1`, no PowerShell 7 syntax (`??`, `?.`, ternary, `-AsHashtable`)
- `Invoke-WebRequest -UseBasicParsing`, `ConvertFrom-Json` on `PSCustomObject`
- Downloads use `System.Net.HttpWebRequest` with `AddRange()` for resume
- Parallelism uses `Start-Job`, so no runspace boilerplate is needed
- TLS 1.2 is enabled explicitly, because 5.1 does not default to it
- The interactive `menu.ps1` uses only `[Console]::ReadKey`, `Read-Host`,
  `Start-Process -PassThru` and `System.IO.DriveInfo`, all present in 5.1; it
  falls back to a plain prompt when input is redirected
- Verified by parsing all four scripts with the PowerShell 5.1 AST parser and by
  running `download.ps1 -DryRun`, `status.ps1` and `menu.ps1` in this folder

## 5. Ventoy 1.1.19, MBR, exFAT

- `ventoy.json` uses only documented plugins: `control`, `theme`, `menu_alias`,
  `menu_class`. No undocumented keys are relied on.
- Theme file paths and icon classes are root-relative with `/`, per the Ventoy
  documentation; the theme's own assets are resolved relative to `theme.txt`.
- `VTOY_DEFAULT_SEARCH_ROOT` is `/ISO`, so only this library is listed; Ventoy's
  own menus (Ventoy Plugson, boot-from-local-disk, etc.) are unaffected.
- MBR + Legacy BIOS and x86_64 UEFI both read the same `ventoy.json`.
- exFAT imposes no 4 GB limit, so every image here fits. Individual images are
  1.1-6.5 GB.
- Icons are PNG with alpha, which is what GRUB2 gfxmenu expects.

## 6. Flagged, unsupported or manual

| Item | State | Reason |
| --- | --- | --- |
| `bliss-os` | unavailable | BlissLabs paused public images; no current ISO or checksum exists. `manifest.json` carries the reason and the official status page instead of a stale URL |
| `kali-linux-live`, `blackarch-slim`, `parrot-security`, `caine-linux` | manual | Supplied by you for isolated lab use; verified once a reference checksum exists |
| MemTest86+ | ZIP workaround | Upstream only publishes `mt86plus_9.00_x86_64.iso.zip`; the ZIP is verified, the ISO extracted, the archive removed |
| Puppy Linux | SHA-512 | Upstream publishes SHA-512 checksums only |
| Garuda Linux | GRUB2 fallback documented | Garuda is on Ventoy's tested-OS list and in Ventoy 1.1.18's out-of-box ISO-remount table (Garuda 260309). Some machines black-screen on the normal boot entry, for which Garuda's forum and Ventoy users recommend choosing the GRUB2 entry for that ISO |
| OpenPGP signatures | not implemented | Checksum files are fetched over HTTPS but signatures are not validated |

## 7. When a source moves

If an entry reports `unresolved`, the upstream index changed shape. The reason
line names the URL and the pattern that failed. Typical fixes in
`Scripts\manifest.json`:

- New Ubuntu LTS: change `releases.ubuntu.com/26.04/` to the new release
  directory (two places: `indexUrl` and `urlBase`).
- New NixOS stable channel: change `nixos-26.11` in both `isoUrl` and
  `checksumUrl`.
- New SystemRescue or MemTest86+ release: update the version directory in the
  `isoUrl` / `indexUrl`.
- Fedora, Mint, MX, Puppy and GParted need no edits: their indexes always point at
  the current release.
- Garuda needs no edits either: the newest dated build directory is discovered from
  the build-server listing. Note that Garuda's own `/iso/latest/...` links can lag
  behind the dated directories (on 2026-12-05 `/iso/latest/garuda/dr460nized/latest.iso`
  still served the 260819 build while `261205/` already existed), which is why the
  resolver deliberately uses the dated directory instead of the `latest` alias.

Never point an entry at a guessed filename. If a project genuinely publishes no
stable ISO, mark the entry `"mode": "unavailable"` with a reason, as done for
Bliss OS.
