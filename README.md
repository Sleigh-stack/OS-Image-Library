<div align="center">

<img src="assets/banner.svg" alt="OS Image Library — a portable Ventoy multiboot library" width="100%">

**A self-contained bootable-ISO library for a Ventoy drive: organised folders, a resumable download manager, real checksum verification, and a dark boot menu.**

[![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391fe?logo=powershell&logoColor=white)](#requirements)
[![Ventoy](https://img.shields.io/badge/Ventoy-1.1.19-f97316)](https://www.ventoy.net/)
[![Platform](https://img.shields.io/badge/platform-Windows-0078d4?logo=windows&logoColor=white)](#requirements)
[![Dependencies](https://img.shields.io/badge/dependencies-none-22c55e)](#dependencies)
[![License](https://img.shields.io/badge/license-not%20selected-6b7280.svg)](#license)

</div>

---

## Overview

This repository is the *contents* of a portable multiboot drive, not an installer. Copy it to the root of a
Ventoy-formatted disk and you get:

- a predictable folder layout (`ISO/General`, `ISO/Security`, `ISO/Recovery`, `ISO/Lightweight`, `ISO/Experimental`),
- an interactive PowerShell menu that shows what is present, what is missing and how much space is left,
- a download manager that resolves the *current* official release, resumes interrupted transfers and verifies
  the published checksum,
- a dark GRUB2 theme with per-image aliases and icons, rendered locally.

Everything is path-independent: scripts locate themselves through `$PSScriptRoot` and resolve the library root
as their parent, and `ventoy.json` uses root-relative paths, so the drive letter can change freely.

> **IMPORTANT**
> Nothing here formats a disk, repartitions a drive, installs Ventoy or changes firmware settings. Ventoy must
> already be installed on the target drive.

---

## Table of contents

- [Features](#features)
- [Architecture](#architecture)
- [Requirements](#requirements)
- [Deployment](#deployment)
- [Usage](#usage)
- [What gets downloaded](#what-gets-downloaded)
- [Configuration](#configuration)
- [Project structure](#project-structure)
- [Dependencies](#dependencies)
- [Contributing](#contributing)
- [Roadmap](#roadmap)
- [Limitations](#limitations)
- [License](#license)

---

## Features

**Library layout and menu**

- Category folders that map to readable boot-menu groups.
- Interactive menu (`START.cmd` or `Scripts/menu.ps1`) listing every manifest entry with its state, free space
  and partial download size.
- Multi-selection with range and comma syntax (`1-15`, `2-5`, `1,4`), select-all and clear.
- Live progress: per-image bars, one overall bar, transfer speed, ETA and remaining free space.
- Leave the menu with `Q` while a download runs — the transfer continues in a hidden child process.

**Download manager**

- **Official sources only.** Every managed entry has a resolver in `Scripts/manifest.json` that reads a
  machine-readable index published by the project (checksum lists, `releases.json`, SourceForge release feeds,
  sidecar `.sha256` files). The current version is discovered at run time, never guessed.
- **Resumable.** Data goes to `<target>.part` and continues with HTTP range requests; state lives in
  `Persistence/download-state.json`, so a reboot continues from the same byte offset.
- **Verified.** SHA-256 or SHA-512 against the official checksum; a mismatch discards the partial file and
  retries from the start.
- **Idempotent.** An image that already matches its checksum is left alone.
- **Two concurrent transfers** by default, four retries with increasing delay, persistent logs and per-image
  progress files.

**Boot menu**

- `ventoy.json` uses only `ventoy.net` plugins: `control`, `theme`, `menu_alias` and `menu_class`.
- Dark GRUB2 theme rendered into this project: gradient background, translucent panel, blue selection bar with
  a left accent, rounded progress bar. All assets are local — nothing is fetched at boot.

---

## Architecture

```mermaid
flowchart TB
  subgraph Entry["Entry points"]
    CMD["START.cmd"]
    Menu["Scripts/menu.ps1<br/>interactive"]
    DL["Scripts/download.ps1<br/>CLI + worker"]
  end

  subgraph Core["Shared code path"]
    Manifest["manifest.json<br/>sources · resolvers · checksums"]
    Resolve["Resolver<br/>sums-index · fedora-json · listing-sums · sidecar"]
    State["Persistence/download-state.json<br/>byte offsets"]
    Logs["Logs/<br/>download · verify · progress"]
  end

  subgraph Disk["Target drive"]
    ISO["ISO/<br/>General · Security · Recovery<br/>Lightweight · Experimental"]
    Theme["ventoy/theme + ventoy.json"]
    Checks["Checksums/<br/>sha256 · sha512"]
  end

  CMD --> Menu
  Menu -->|"spawns hidden child"| DL
  DL --> Resolve
  Resolve --> Manifest
  DL --> State
  DL --> Logs
  DL -->|".part then rename"| ISO
  DL --> Checks
  Menu --> Theme
  Verify["Scripts/verify.ps1"] --> Checks
  Status["Scripts/status.ps1"] --> State
```

The design constraint that shaped this: **the menu and the command line share one download code path.** The
menu builds a plan and hands it to `download.ps1` as a child process, so resume, retry, checksum and archive
handling exist exactly once.

---

## Requirements

| Requirement | Notes |
|---|---|
| Windows | PowerShell 5.1 (built in — no modules, no extra software) |
| Ventoy | Already installed on the target drive (built and validated against 1.1.19) |
| Drive | MBR, exFAT recommended by Ventoy; tested target was a 1 TB external disk |
| Network | HTTPS access to the upstream distribution mirrors |

No administrator rights are needed to run the menu or download images. Execution policy may require the
`-ExecutionPolicy Bypass -File` form shown below.

---

## Deployment

1. Plug in the Ventoy drive and note its letter (examples use `E:`).
2. Copy **the contents of this repository** to the **root** of the drive — not the folder itself:

   ```text
   E:\START.cmd
   E:\QUICKSTART.txt
   E:\Scripts\
   E:\ISO\
   E:\ventoy\
   E:\Checksums\
   E:\Persistence\
   E:\Logs\
   E:\Documentation\
   ```

3. If the drive already has `\ventoy\ventoy.json` or a `\ventoy\theme` folder, back it up first — this
   project's versions replace them.

To avoid overwriting images you already have, copy only new or newer files:

```powershell
robocopy "D:\OS-Image-Library" E:\ /E /XO
```

> **CAUTION**
> `ventoy/ventoy.json` controls the entire boot menu. Merging it with an existing configuration by hand is
> safer than letting a copy overwrite it silently.

---

## Usage

### Interactive menu (recommended)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Scripts\menu.ps1
```

| Key | Action |
|---|---|
| `1`-`15`, `2-5`, `1,4` | Toggle the selection |
| `A` / `N` | Select every downloadable image / clear the selection |
| `D` | Download the selection; with nothing selected, every missing image |
| `R` | Resume interrupted downloads |
| `V` | Verify every image present against its checksum |
| `L` | Show the download log |
| `Q` | Leave the menu (transfers continue) |

### Preview, then download

```powershell
.\Scripts\download.ps1 -DryRun      # resolve everything, download nothing
.\Scripts\download.ps1              # download managed images
```

### Check and watch

```powershell
.\Scripts\verify.ps1                # hash present images against Checksums/
.\Scripts\verify.ps1 -Quick         # presence only
.\Scripts\status.ps1                # human-readable state
.\Scripts\status.ps1 -Json          # machine-readable
```

---

## What gets downloaded

| Category | Image | Saved as |
|---|---|---|
| General | Ubuntu Desktop LTS | `ISO\General\ubuntu-desktop-amd64.iso` |
| General | Fedora Workstation | `ISO\General\fedora-workstation-live-x86_64.iso` |
| General | Garuda Linux KDE Dr460nized | `ISO\General\garuda-linux-dr460nized-x86_64.iso` |
| General | Linux Mint Cinnamon | `ISO\General\linuxmint-cinnamon-64bit.iso` |
| General | NixOS Graphical | `ISO\General\nixos-graphical-x86_64-linux.iso` |
| General | MX Linux Xfce | `ISO\General\mx-linux-xfce-x64.iso` |
| Lightweight | Puppy Linux (TrixiePup64 Wayland) | `ISO\Lightweight\puppy-linux-x86_64.iso` |
| Recovery | SystemRescue | `ISO\Recovery\systemrescue-amd64.iso` |
| Recovery | MemTest86+ | `ISO\Recovery\memtest86plus-x86_64.iso` |
| Recovery | GParted Live | `ISO\Recovery\gparted-live-amd64.iso` |

Files land under **stable local names** (not upstream versioned names) so the boot menu never breaks when a
release changes; the exact version fetched is recorded in `Checksums\<id>.sha256|sha512`.

Reserved by design, not downloaded:

- `ISO\Security\` — Kali Live, BlackArch Slim, Parrot Security, CAINE. Supply these yourself (see
  [Documentation/README.md](Documentation/README.md) §6) and record or supply their checksums.
- `ISO\Experimental\bliss-os-x86_64.iso` — flagged **unavailable**: BlissLabs publishes no current public
  image, so no URL is invented for it.

> **NOTE**
> No ISO binaries are committed to this repository. It ships the library *system*, not the images.

---

## Configuration

`Scripts/manifest.json` is the single source of truth:

| Key | Meaning |
|---|---|
| `libraryName` | Display name used by the menu |
| `settings.maxConcurrent` | Parallel transfers (default 2) |
| `settings.retries`, `retryDelaySeconds` | Retry policy |
| `settings.bufferSize`, `userAgent` | Transfer tuning |
| `items[].resolve` | Per-image resolver: `sums-index`, `fedora-json`, `listing-sums`, sidecar checksum |
| `items[].mode` | `managed` (downloadable) or `manual` (supplied by you) |

Adding an image: add a manifest entry with a resolver, or drop the ISO anywhere under `ISO\` and add a
`menu_alias` / `menu_class` entry for it.

---

## Project structure

```
OS-Image-Library/
├── assets/banner.svg
├── ISO/
│   ├── General/          # desktop distributions
│   ├── Security/         # lab images you supply
│   ├── Recovery/         # rescue and diagnostics
│   ├── Lightweight/      # small-footprint systems
│   └── Experimental/     # flagged or paused experiments
├── Scripts/
│   ├── manifest.json     # sources, resolvers, metadata
│   ├── menu.ps1          # interactive menu
│   ├── download.ps1      # resolver, resume, retry, verify, extract
│   ├── verify.ps1        # checksum verification (-Record to store a hash)
│   └── status.ps1        # state, human or -Json
├── ventoy/
│   ├── ventoy.json       # control · theme · menu_alias · menu_class
│   └── theme/            # background, panel, icons (all local)
├── Documentation/
│   ├── README.md         # the full manual
│   └── Compatibility.md  # persistence support per distribution
├── Checksums/            # recorded hashes per image id
├── Persistence/          # download state and optional .dat files
├── Logs/                 # download, verify and per-image progress
├── START.cmd
├── QUICKSTART.txt
└── README.md
```

---

## Dependencies

**None.** PowerShell 5.1 ships with Windows, and the scripts use only built-in cmdlets and .NET classes.
Ventoy itself is a prerequisite on the drive, distributed under its own license (GPLv3) — it is **not**
vendored here.

---

## Contributing

- Add a distribution by extending `Scripts/manifest.json` with a resolver that reads an official index. A
  hard-coded version URL is not accepted — it breaks silently on the next release.
- Keep the scripts path-independent: `$PSScriptRoot`, no absolute drive letters.
- Verify a change with `-DryRun` before opening a pull request, and say which images you resolved.
- Update `Documentation/README.md` when behaviour changes; the manual is the contract.

---

## Roadmap

- [ ] `-Parallel` verification of large images with a hash manifest cache
- [ ] OpenPGP signature verification alongside checksums
- [ ] Manifest schema validation on startup with a readable error
- [ ] Optional per-image size pre-check before the plan is confirmed
- [ ] A second theme (light, high-contrast) for accessibility

---

## Limitations

- Checksums prove a file arrived intact and matches what the project published; they do **not** replace
  OpenPGP signature checks, which are not implemented. Checksum files themselves are fetched over HTTPS.
- SourceForge-hosted images (MX Linux, Puppy Linux) redirect to mirrors. If a mirror refuses HTTP range
  requests, that image restarts from zero instead of resuming; the script logs it and continues.
- Puppy Linux publishes SHA-512 sums, so that image is verified with SHA-512.
- The boot menu has been validated as configuration (schema, paths, asset presence) — it has not been booted
  from real hardware from inside this project. Boot the drive once and inspect the menu.

> **WARNING**
> The `ISO\Security\` images are penetration-testing and forensics environments. They are intended for
> isolated, authorised, educational labs only. Using them against systems you do not own or have written
> permission to test is illegal in most jurisdictions.

---

## License

No license has been selected for this repository, so all rights are reserved. Each downloaded image remains
under its own upstream license; Ventoy is GPLv3 and is not redistributed here. This project downloads from
official sources and verifies published checksums; it does not redistribute third-party images.

---

<div align="center">
<sub>Resolve the current release. Resume the transfer. Verify the hash. Never ship an untested image.</sub>
</div>
