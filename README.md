# README

This is my NixOS setup. There are some nice things.

- Impermanence with btrfs
- Hibernation for a laptop computer
- Home manager
- A custom Quartus Prime Pro package (`quartus-prime-pro/`) — installers must be
  imported by hand, see below

## Password Management

Generate a hash and save it to `/persist/etc/nixos-passwords/j-nac_hash.txt`:

```sh
mkpasswd -m sha-512 | sudo tee /persist/etc/nixos-passwords/j-nac_hash.txt
sudo chown root:root /persist/etc/nixos-passwords/j-nac_hash.txt
sudo chmod 600 /persist/etc/nixos-passwords/j-nac_hash.txt
```

The mode matters: the file holds a password hash, and anything world-readable
can be taken away and cracked offline at leisure.

## Symlinking

`/etc/nixos` is persisted as a *directory* (see `environment.persistence` in
`configuration.nix`), so it cannot itself be a symlink to `~/.nixos-config` —
the bind mount and the symlink would fight. Link the contents instead:

```sh
sudo find /etc/nixos -maxdepth 1 -type l -delete
sudo ln -s /home/j-nac/.nixos-config/* /etc/nixos
```

Redo this whenever a file is added or removed. The `find -type l -delete` step
matters: the glob only ever *adds* links, so deleting a file from the repo
leaves a dangling link behind (`gemini.md` and `secrets` were both stale this
way). To check for dangling links at any time:

```sh
find /etc/nixos -maxdepth 1 -xtype l
```

Note that `j-nac_hash.txt` lives in `/persist/etc/nixos-passwords/`, not here —
if a copy shows up in `/etc/nixos`, it is a leftover and can be removed.

## What gets cleared on boot

The rollback resets the root subvolume, which covers `/tmp`, `/var/tmp`,
`~/.cache` and `~/.local/share/Trash`. Two things needed more than that:

- **Scratch data inside persisted paths.** Files deleted from a bind-mounted
  directory such as `~/Downloads` go to a `.Trash-1000` at the top of that mount,
  on the persist subvolume, rather than the home trash. Electron apps also keep
  their caches beside their logins in `~/.config`. `systemd.tmpfiles.rules`
  removes both. The rules are boot-only, so neither `nixos-rebuild switch` nor
  resuming from hibernation touches them. Add new Electron apps to the rule.
- **`old_roots`.** The 30 days of old roots stay as a way to recover anything that
  should have been persisted, but the rollback empties `/tmp`, `/var/tmp`,
  `~/.cache`, the trash and the Klipper history in them first.

Some regenerable data stays persisted because rebuilding it on every boot costs
more than keeping it: the Baloo index, Steam's shader cache, `~/.cargo/registry`
and container images.

## VS Code extensions

Extensions are declared in `configuration.nix`; home-manager symlinks each one
into `~/.vscode/extensions/<publisher>.<name>` from the store. VS Code's
auto-update used to override that — it downloaded the same extension from the
marketplace into `<publisher>.<name>-<version>/` and ran that instead, so the
declared version was never the one in use and 1.2 GB of duplicates accumulated
in `/persist`. `extensions.autoUpdate`, `extensions.autoCheckUpdates` and
`update.mode` are now off, so extensions move only when nixpkgs moves.

The duplicates already on disk have been cleared. To confirm it has stayed that
way, every entry in the directory should be a symlink into the store:

```sh
find ~/.vscode/extensions -maxdepth 1 -mindepth 1 ! -type l
```

Only VS Code's own `extensions.json` and `.obsolete` should come back. A
`<publisher>.<name>-<version>/` directory in that output is a marketplace copy
shadowing a declared extension — quit VS Code and delete it.

## VS Code settings

`~/.config/Code/User/settings.json` is a real file, not a store symlink. VS Code
writes to it at startup — the settings editor saves there and extensions push
their own keys back into it — and a store symlink made every launch fail with

```
Unable to write file 'vscode-userdata:/home/j-nac/.config/Code/User/settings.json'
(EROFS: read-only file system)
```

So home-manager's link for that one path is disabled and a `home.activation`
step copies the generated settings over it instead. `configuration.nix` is still
the source of truth: anything VS Code writes at runtime is overwritten by the
next `nixos-rebuild switch`, so settings worth keeping belong in
`programs.vscode.profiles.default.userSettings`.

## Quartus Prime Pro installers

As of September 2026 the installers can no longer be fetched automatically.
Altera/Intel put the download CDN behind Akamai bot protection: every path under
`downloads.intel.com/akdlm/software/acdsinst` and `download.altera.com` answers
403 to anything that is not a real browser, including the Quartus *Lite* URLs
nixpkgs itself still points at. `quartus.nix` therefore uses `requireFile`
rather than `fetchurl`.

Six files are needed (an Altera account is required), from the "Individual
Files" tab of
<https://www.altera.com/downloads/fpga-development-tools/quartus-prime-pro-edition-design-software-version-26-1-linux>:

| File | Size | Tab |
| --- | --- | --- |
| `QuartusProSetup-26.1.0.110-linux.run` | 3.3 GB | Quartus Prime Pro |
| `QuartusProSetup-part2-26.1.0.110.qdz` | 5.1 GB | Quartus Prime Pro |
| `QuartusProDriversSetup-26.1.0.110-linux.run` | 9.1 MB | Quartus Prime Pro |
| `QuestaSetup-26.1.0.110-linux.run` | 4.4 GB | Questa (drop if `withQuesta = false`) |
| `agilex_common-26.1.0.110.qdz` | 5.0 GB | Devices |
| `agilex3-26.1.0.110.qdz` | 355 MB | Devices |

`agilex_common` is a shared dependency pulled in by any Agilex family; add more
`<device>-26.1.0.110.qdz` files (and their hashes, to `deviceFileHashes` in
`quartus.nix`) only if `supportedDevices` grows. Then import them:

```sh
./quartus-prime-pro/import-installers.sh ~/Downloads
```

That runs `nix-store --add-fixed sha256` on each file and pins it with a GC root
under `/nix/var/nix/gcroots/quartus-prime-pro`. The GC root is the point: these
~18 GB were collected by a `nix-collect-garbage` once already, and now that the
CDN is closed they cannot simply be fetched again.

## Pinned inputs

impermanence, home-manager, NUR, plasma-manager and nixos-hardware are pinned to
explicit revisions at the top of `configuration.nix`. To update one, bump its
`rev` and refresh the hash:

```sh
nix-prefetch-url --unpack https://github.com/<owner>/<repo>/archive/<rev>.tar.gz
```

Rebuild with the previous generation still in the boot menu — `systemd-boot`
keeps 10.
