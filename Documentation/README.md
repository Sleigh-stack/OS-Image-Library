# Portable Ventoy Multiboot Library

A self-contained bootable-ISO library for a Ventoy drive: organised ISO folders, a
download manager that fetches the current official releases, integrity
verification, and a dark boot menu with aliases and icons.

Everything is path-independent. Scripts locate themselves through
`$PSScriptRoot`, resolve the library root as their parent folder, and use
root-relative paths (`/ISO/...`) inside `ventoy.json`, so the drive letter can
change freely.

- Target media: Transcend StoreJet 1 TB, MBR, exFAT, Ventoy 1.1.19 (already installed)
- Shell: Windows PowerShell 5.1 (no modules, no additional software)
- Nothing in this project formats, repartitions, installs Ventoy or touches
  firmware settings

## 1. Deploy to the drive

1. Copy **the contents of this folder** (not the folder itself) to the root of the
   Ventoy drive, so the layout becomes `E:\ISO`, `E:\Scripts`, `E:\ventoy`, ...
2. If the drive already has a `\ventoy\ventoy.json` or `\ventoy\theme` folder,
   back it up first — this project's versions replace them.
3. Open PowerShell in the drive root and run the commands below.

```powershell
cd E:\
```

Replace `E:` with the current drive letter.

### The interactive menu (recommended)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Scripts\menu.ps1
```

Double-clicking `START.cmd` in the library root opens the same menu; it uses
only paths relative to itself, needs no administrator rights and works from any
drive letter. `QUICKSTART.txt` has the short copy-and-launch checklist.

It lists every manifest entry with its state, the free space on the drive and
how much partial data is already on disk:

| Key | Action |
| --- | --- |
| `1`-`15`, `2-5`, `1,4` | toggle the selection |
| `A` / `N` | select every downloadable image / clear the selection |
| `D` | download the selection; with nothing selected, every image still missing |
| `R` | resume interrupted downloads from their byte offset |
| `V` | verify every image that is present against its checksum |
| `L` | show the download log |
| `Q` | leave the menu |

Downloads are carried out by `download.ps1` in a hidden child process, so the
menu and the command line share one resolver, resume, retry and checksum code
path. A plan is resolved first, and the confirmation shows the total size next
to the free space before anything is transferred. While a transfer runs the menu
shows a bar per image plus one overall bar, the transfer speed, the remaining
time and the free space.

Manually supplied lab images and the entry flagged unavailable upstream stay in
the list with their state; the menu never invents a URL for them. Pressing `Q`
while watching a download steps out of the way and the transfer continues, so
the next menu session shows it again. Ctrl+C ends the menu only - partial files
stay on disk and resume later.

### Preview, then download

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Scripts\download.ps1 -DryRun
powershell -NoProfile -ExecutionPolicy Bypass -File .\Scripts\download.ps1
```

`-DryRun` resolves every source and prints the plan without downloading anything.
The second command downloads the managed images, two at a time, verifying each
against its official checksum.

If script execution is already allowed on your machine you can use the shorter
form:

```powershell
.\Scripts\download.ps1 -DryRun
.\Scripts\download.ps1
```

### Check, and watch

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Scripts\verify.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\Scripts\status.ps1
```

`verify.ps1 -Quick` reports presence without hashing; `status.ps1 -Json` gives
machine-readable output.

## 2. What gets downloaded

| Category | Image | Saved as |
| --- | --- | --- |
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

Files are saved under stable local names (not upstream versioned names) so the
boot menu never breaks when a new release appears. The exact version that was
fetched is written into the matching `Checksums\<id>.sha256|sha512` file.

Not downloaded, reserved by design:

- `ISO\Security\` — Kali Linux Live, BlackArch Slim, Parrot Security, CAINE.
  These are supplied by you (see section 6).
- `ISO\Experimental\bliss-os-x86_64.iso` — flagged **unavailable**. BlissLabs has
  paused all public Bliss OS images and publishes no current ISO or checksum, so
  no URL is invented for it.

## 3. Folder layout

```
ISO/General        general-purpose desktop distributions
ISO/Security       manually supplied security / forensics lab images
ISO/Experimental   flagged or paused experiments
ISO/Lightweight    small-footprint systems
ISO/Recovery       rescue, partitioning and memory diagnostics
Scripts            menu.ps1, download.ps1, verify.ps1, status.ps1, manifest.json
START.cmd           double-click entry point for the interactive menu
QUICKSTART.txt      short checklist for copying to the Ventoy drive
Persistence        optional Ventoy persistence .dat files
Checksums          reference checksums recorded from official sources
Logs               persistent logs and live progress files
Documentation      this file and Compatibility.md
ventoy             ventoy.json and the boot menu theme
```

## 4. How the download manager behaves

- **Official sources only.** Every managed entry has a resolver in
  `Scripts\manifest.json` that reads a machine-readable index published by the
  project (checksum lists, `releases.json`, SourceForge release feeds, sidecar
  `.sha256` files). The current version is discovered at run time, never guessed.
- **Two concurrent downloads** by default (`-MaxConcurrent 3` to change).
- **Resumable.** Data goes to `<target>.part` and is continued with HTTP range
  requests. State lives in `Persistence\download-state.json`, so stopping the
  script, closing the window or rebooting continues from the same byte offset.
- **Automatic retries** (4 attempts with increasing delay). A checksum mismatch
  discards the partial file and starts that image again.
- **Archives** are saved as `<target>.zip.part`, verified with the same checksum
  rules, then unpacked in `Persistence\extract\<id>` and moved into place. Nothing
  temporary is ever written under `ISO\`, so an unfinished or half-unpacked image
  cannot show up as a bootable menu entry.
- **Progress** shows percentage, transfer speed, ETA per image and a combined
  total, and the same figures are visible in `status.ps1` from another window.
- **Skips finished work.** An image that already matches its official checksum is
  left alone. `-Force` re-downloads anyway, `-TrustExisting` skips hashing large
  existing files.
- **Persistent logs.** `Logs\download.log`, `Logs\verify.log` and per-image
  progress files under `Logs\progress\`.
- **Flags problems instead of guessing.** An entry that cannot be resolved is
  reported as `unresolved` with the reason, and unavailable entries are listed
  explicitly.

Useful options:

```powershell
.\Scripts\download.ps1 -DryRun
.\Scripts\download.ps1 -Category Recovery
.\Scripts\download.ps1 -Only ubuntu-desktop,mx-linux
.\Scripts\download.ps1 -MaxConcurrent 3
.\Scripts\download.ps1 -Force
```

MemTest86+ is only published as a ZIP. Its archive hash is the official one, the
ISO is extracted from the verified archive, and the ZIP is removed afterwards.

## 5. Boot menu

`ventoy\ventoy.json` configures Ventoy with `ventoy.net` plugins only:

- `control` — searches `/ISO` only, tree view, 30 second timeout, hides dot files
- `theme` — `/ventoy/theme/theme.txt`, 1920x1080, GUI mode, VTOY version colour
- `menu_alias` — readable folder names ("General Purpose Systems") and readable
  image names ("Ubuntu Desktop LTS (amd64)")
- `menu_class` — one icon per image and per folder, from
  `ventoy\theme\icons\<class>.png`

The theme is a dark GRUB2 theme rendered locally into this project: gradient
background, translucent panel, blue selection bar with a left accent, rounded
progress bar. All assets are inside `ventoy\theme\`, so nothing is fetched at boot.

Adding a new image: drop the ISO anywhere under `ISO\` and it appears on the next
boot. Add an alias and icon by appending entries to `menu_alias` / `menu_class`.

## 6. Lab images supplied by you

Place the official ISOs at:

```
ISO\Security\kali-linux-live-amd64.iso
ISO\Security\blackarch-slim-x86_64.iso
ISO\Security\parrot-security-amd64.iso
ISO\Security\caine-linux-amd64.iso
```

Then record and check integrity:

```powershell
.\Scripts\verify.ps1 -Only kali-linux-live -Record
.\Scripts\verify.ps1 -Only kali-linux-live
```

`-Record` stores a SHA-256 the first time. For a stronger guarantee, save the
official checksum next to it instead — any line-based file works:

```
Checksums\kali-linux-live.sha256
```

with content `"<official hash> *kali-linux-live-amd64.iso"`. `verify.ps1` picks it
up automatically (no `-Record` needed).

These environments are intended for isolated, authorised educational labs only.

## 7. Optional persistence

Ventoy supports persistence only for some distributions. Persistent images
(`.dat` files) have to be created with Ventoy's own tooling on Linux
(`CreatePersistentImg.sh`) or downloaded ready-made from the Ventoy project, so
none are shipped here. When you have them, put them in `Persistence\` and add to
`ventoy\ventoy.json`:

```json
"persistence": [
  { "image": "/ISO/General/ubuntu-desktop-amd64.iso", "backend": "/Persistence/ubuntu-casper-rw.dat" },
  { "image": "/ISO/General/linuxmint-cinnamon-64bit.iso", "backend": "/Persistence/mint-casper-rw.dat" },
  { "image": "/ISO/General/mx-linux-xfce-x64.iso", "backend": "/Persistence/mx-persist.dat" }
]
```

Only Ubuntu, Linux Mint and MX Linux are from the Ventoy-supported list here.
See `Documentation\Compatibility.md` for the label each distribution expects and
why Fedora, NixOS, Puppy and CAINE are excluded.

The configuration ships without active persistence entries on purpose: a
`persistence` entry whose backend file is missing would change boot behaviour for
no benefit.

## 8. Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `running scripts is disabled on this system` | Use the `-ExecutionPolicy Bypass -File` form shown above |
| `unresolved` for an image | The upstream index changed or is offline; the reason is printed and logged |
| Download stalls at the same byte offset | Stop with Ctrl+C and run again — the `.part` file is resumed |
| `verify.ps1` says FAIL | Delete that ISO (and its `.part`) and download it again |
| Drive letter changed | Nothing to do; all paths are relative |
| Menu shows no icons | The theme folder must be at `\ventoy\theme\`; check `ventoy.json` paths use `/` |
| Garuda black-screens from the menu | This is a firmware/driver issue some machines have with Garuda's normal boot entry. Select the image, then choose the **GRUB2** boot option on the next screen |
| Image does not appear in the menu | Ventoy only lists `ISO\` (VTOY_DEFAULT_SEARCH_ROOT); check the file extension and that it is not a dot-file |

## 9. Honest limitations

- Checksums prove a file arrived intact and matches what the project published;
  they do not replace OpenPGP signature checks. Signature verification is not
  implemented, and checksum files themselves are fetched over HTTPS.
- SourceForge-hosted images (MX Linux, Puppy Linux) redirect to mirrors. If a
  mirror refuses HTTP range requests, that image restarts from zero instead of
  resuming; the script logs it and continues.
- Puppy Linux publishes SHA-512 sums, so that one image is verified with SHA-512.
- Bliss OS is intentionally not downloadable (no current official release).
- The boot menu has not been booted from real hardware from inside this project;
  it was validated as configuration (schema, paths, asset presence) only. Boot the
  drive and inspect the menu once after transferring.
