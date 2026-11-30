{ config, lib, pkgs, ... }:

let
  # Pinned inputs. Without a rev + sha256 these re-resolve their branch about
  # once an hour, so two rebuilds minutes apart could produce different systems
  # and there was no way to roll an input back.
  #
  # To update one: bump `rev`, then run
  #   nix-prefetch-url --unpack https://github.com/<owner>/<repo>/archive/<rev>.tar.gz
  # and paste the hash it prints into `sha256`.
  pinned =
    { owner, repo, rev, sha256 }:
    builtins.fetchTarball {
      url = "https://github.com/${owner}/${repo}/archive/${rev}.tar.gz";
      inherit sha256;
    };

  impermanence = pinned {
    owner = "nix-community";
    repo = "impermanence";
    rev = "fa627f4c8b8e92f58f58a73d99ee4e1304e64eb2";
    sha256 = "0d5kqn1ymwwgwxf79vxvy7ywvnpc35ys5wzicgwjw2mrc5fxwi5k";
  };
  home-manager = pinned {
    owner = "nix-community";
    repo = "home-manager";
    rev = "99c9ec63390f1d8c14d95d9e8b17cc29cfbd4e11";
    sha256 = "104fyvr2s3xmx1qnz773qkw8ffighfqaaf1h8sizci3vw0s3pr7k";
  };
  nur-source = pinned {
    owner = "nix-community";
    repo = "NUR";
    rev = "736f87ee5d3538fb0c92ef5d8286900f0a952de3";
    sha256 = "03pp3pv7684w6hzqx9lhv0p77bvdb199g43ynx222y5chp0pfb53";
  };
  plasma-manager = pinned {
    owner = "nix-community";
    repo = "plasma-manager";
    rev = "a19a2a029fa180911bd89c554dca1616e10f4c1d";
    sha256 = "1m45385zs1bm1f6ligs2r00q4r9zaqr4rp0wggvvfwrh629mk64d";
  };
  nixos-hardware = pinned {
    owner = "NixOS";
    repo = "nixos-hardware";
    rev = "0471accf8d0a8210b31d947497d179ecc99e0021";
    sha256 = "0k8asy55nd9cn7vmvdpqm8zmpjc3zwhgd51cdndj4dg4y7dyyxqw";
  };
in
{
  imports =
    [
      ./hardware-configuration.nix
      "${impermanence}/nixos.nix"
      "${home-manager}/nixos"
      "${nixos-hardware}/lenovo/legion/16aph8/default.nix"
    ];

  nixpkgs.overlays = [
    (final: prev: {
      nur = import nur-source { pkgs = prev; };
      quartus-prime-pro = prev.callPackage ./quartus-prime-pro/package.nix { };

      # The nixpkgs desktop entry has no Categories line, so Plasma files
      # LTspice under Lost & Found. Use the same categories as KiCad, which
      # puts it in the Science menu. Drop this once nixpkgs sets them itself.
      ltspice = prev.ltspice.overrideAttrs (old: {
        desktopItems = map (item: item.override { categories = [ "Science" "Electronics" ]; }) old.desktopItems;
      });

      # verilator 5.052 compiles its SystemC glue as C++20, so the generated
      # code references sc_core::sc_api_version_3_0_2_cxx202002L. nixpkgs
      # builds systemc with -DCMAKE_CXX_STANDARD=17, which only exports
      # ...cxx201703L, so linking the make_hello_sc example during verilator's
      # check phase dies on an undefined reference and the rebuild fails.
      # That version symbol is deliberate ABI poisoning upstream: the standard
      # is baked into the name precisely so a mismatch fails at link time
      # rather than corrupting at runtime. So the fix is to match the two, not
      # to skip the test — a C++17 libsystemc genuinely cannot be linked
      # against anything verilator emits.
      #
      # Scoped to verilator's own input rather than overriding systemc
      # globally, since any other C++17 consumer of systemc would break the
      # same way in reverse. Drop this once nixpkgs bumps the standard itself.
      verilator = prev.verilator.override {
        systemc = prev.systemc.overrideAttrs { cmakeFlags = [ "-DCMAKE_CXX_STANDARD=20" ]; };
      };
    })
  ];
  nixpkgs.config.allowUnfree = true;
  home-manager.useGlobalPkgs = true;
  home-manager.useUserPackages = true;


  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  # /boot is 975M and each generation costs ~66M of kernel + initrd, so roughly
  # 13 fit. Cap below that or a rebuild eventually fails on a full ESP.
  boot.loader.systemd-boot.configurationLimit = 10;
  boot.loader.efi.canTouchEfiVariables = true;

  boot.kernelPackages = pkgs.linuxPackages_latest;

  boot.kernelParams = [
    "btusb.enable_autosuspend=n"
    "nvme_core.default_ps_max_latency_us=0"
  ];

  # Impermanence and roll back
  boot.initrd.systemd.services.rollback = {
    description = "Rollback BTRFS root subvolume to a pristine state";
    wantedBy = [ "initrd.target" ];
    after = [
      "dev-disk-by\\x2duuid-e11859a0\\x2d2ba3\\x2d4876\\x2da482\\x2d0805706c2527.device"
      # systemd's generator creates this in the initrd whenever resume= is on the
      # kernel command line. Both it and this unit set DefaultDependencies=no, so
      # without an ordering they start in parallel and race: either the live root
      # subvolume gets moved into old_roots out from under the session about to
      # be resumed, or the hibernation image loads mid btrfs-subvolume-delete.
      # If resume succeeds we never get here; if it declines, it exits 0 and the
      # rollback proceeds as normal.
      "systemd-hibernate-resume.service"
    ];
    requires = [ "dev-disk-by\\x2duuid-e11859a0\\x2d2ba3\\x2d4876\\x2da482\\x2d0805706c2527.device" ];
    before = [ "sysroot.mount" ]; # Run BEFORE the root filesystem is mounted
    unitConfig.DefaultDependencies = "no";
    serviceConfig.Type = "oneshot";
    script = ''
      mkdir -p /btrfs_tmp
      mount -t btrfs -o subvolid=5 /dev/disk/by-uuid/e11859a0-2ba3-4876-a482-0805706c2527 /btrfs_tmp
      if [[ -e /btrfs_tmp/root ]]; then
          mkdir -p /btrfs_tmp/old_roots
          timestamp=$(date --date="@$(stat -c %Y /btrfs_tmp/root)" "+%Y-%m-%-d_%H:%M:%S")
          mv /btrfs_tmp/root "/btrfs_tmp/old_roots/$timestamp"
      fi

      delete_subvolume_recursively() {
          IFS=$'\n'
          for i in $(btrfs subvolume list -o "$1" | cut -f 9- -d ' '); do
              delete_subvolume_recursively "/btrfs_tmp/$i"
          done
          btrfs subvolume delete "$1"
      }

      # Optional: Clean up old roots older than 30 days to save space.
      # Note: rm -rf does NOT work on BTRFS subvolumes; use the function above.
      for old in $(find /btrfs_tmp/old_roots/ -maxdepth 1 -mindepth 1 -mtime +30); do
          delete_subvolume_recursively "$old"
      done

      # old_roots is kept as a safety net for files that should have been
      # persisted, not for scratch data. Without this, caches, /tmp, trash and
      # the Klipper clipboard history all stayed readable for another 30 days.
      # Empty the directories rather than deleting them: removing a top-level
      # entry bumps the old root's own mtime, and that is what -mtime +30 above
      # reads.
      # `|| true` because a failure here must not abort the rollback (set -e).
      for old in /btrfs_tmp/old_roots/*; do
          find "$old/tmp" "$old/var/tmp" \
              "$old/home/j-nac/.cache" \
              "$old/home/j-nac/.local/share/Trash" \
              "$old/home/j-nac/.local/share/klipper" \
              -mindepth 1 -delete 2>/dev/null || true
      done

      if [[ ! -e /btrfs_tmp/root-blank ]]; then
          echo "ERROR: /btrfs_tmp/root-blank subvolume not found — cannot rollback!" >&2
          umount /btrfs_tmp
          exit 1
      fi

      btrfs subvolume snapshot /btrfs_tmp/root-blank /btrfs_tmp/root
      umount /btrfs_tmp
    '';
  };

  fileSystems."/persist".neededForBoot = true;
  fileSystems."/var/log".neededForBoot = true;

  # These merge with the subvol= options from hardware-configuration.nix.
  # compress=zstd:1 stays cheap on CPU (measured ~1.2x on Quartus binaries,
  # considerably better on source trees); noatime stops a metadata rewrite on
  # every read, which is worth more on a CoW filesystem than on ext4.
  # Both only affect newly written data — to compress what is already there:
  #   sudo btrfs filesystem defragment -r -czstd /nix /persist
  fileSystems."/".options = [ "compress=zstd:1" "noatime" ];
  fileSystems."/nix".options = [ "compress=zstd:1" "noatime" ];
  fileSystems."/persist".options = [ "compress=zstd:1" "noatime" ];
  fileSystems."/var/log".options = [ "compress=zstd:1" "noatime" ];
  environment.persistence."/persist" = {
    hideMounts = true;
    directories = [
      "/var/lib/bluetooth"
      "/var/lib/nixos"
      "/var/lib/systemd/coredump"
      "/etc/NetworkManager/system-connections"
      "/etc/nixos"
      "/var/lib/fwupd"
      "/var/lib/libvirt"      # domain XML — VMs defined in virt-manager vanished on reboot
      "/var/lib/cups"         # configured printers
      "/var/lib/AccountsService"
      "/var/lib/upower"       # battery history
      { directory = "/var/lib/clamav"; user = "clamav"; group = "clamav"; mode = "0755"; }
      { directory = "/var/lib/colord"; user = "colord"; group = "colord"; mode = "u=rwx,g=rx,o="; }
      { directory = "/var/lib/sddm"; user = "sddm"; group = "sddm"; mode = "0750"; }
    ];
    files = [
      "/etc/machine-id"
      # systemd's host key for LoadCredentialEncrypted. libvirt >=12.7 encrypts
      # its secret store against it (virt-secret-init-encryption.service), and
      # /var/lib/libvirt is persisted while /var/lib/systemd is not — so after a
      # rollback the encrypted key survived but the key that decrypts it did
      # not, and libvirtd/virtsecretd died with 243/CREDENTIALS.
      "/var/lib/systemd/credential.secret"
      { file = "/var/keys/secret_file"; parentDirectory = { mode = "u=rwx,g=,o="; }; }
      "/etc/nixos-passwords/j-nac_hash.txt"
    ];
    users.j-nac = {
      directories = [
        "Downloads"
        "Music"
        "Pictures"
        "Documents"
        "Videos"
        "Virtual Machines"
        "GitHub"
        "OneDrive"
        ".nixos-config"
        { directory = ".gnupg"; mode = "0700"; }
        { directory = ".ssh"; mode = "0700"; }
        { directory = ".nixops"; mode = "0700"; }
        { directory = ".local/share/keyrings"; mode = "0700"; }
        { directory = ".local/share/kwalletd"; mode = "0700"; }
        ".local/share/direnv"
        ".mozilla/firefox/default"
        ".config/onedrive"
        ".config/discord"
        ".config/Slack"
        ".config/gh"
        ".config/obsidian"
        ".config/kicad"
        ".config/spotify"
        ".config/spotdl"
        ".local/share/Steam"
        ".steam"
        ".local/share/containers"
        ".local/share/kicad"
        ".claude"
        # Antigravity CLI (agy) state: settings and saved login token under
        # antigravity-cli/, plus the shared config/ (MCP servers, skills,
        # workflows, plugins). 0700 since it holds the auth token.
        { directory = ".gemini"; mode = "0700"; }
        { directory = ".rustup"; user = "j-nac"; group = "users"; mode = "0755"; }
        { directory = ".cargo"; user = "j-nac"; group = "users"; mode = "0755"; }
        ".local/share/PrismLauncher"
        ".local/share/dolphin"
        ".local/share/baloo"
        ".local/state"
        ".config/keepassxc"
        ".altera.quartus"
        ".vscode"             # marketplace extensions, reinstalled every boot
        ".config/Code"        # workspace state, undo history, chat sessions
        ".local/share/pki"    # NSS cert DB — holds the CAC/opensc PKCS#11 enrolment
      ];
      files = [
        ".claude.json"
        ".screenrc"
        ".p10k.zsh"
        ".config/dolphinrc"
        ".config/kdeglobals"
        ".config/mimeapps.list"
        ".local/share/recently-used.xbel"
        ".local/share/user-places.xbel"
        ".config/kwalletrc"
        ".config/plasmashellrc"
        ".config/kwinrc"
        ".config/kwinoutputconfig.json"
        ".config/plasma-org.kde.plasma.desktop-appletsrc"
        ".config/kglobalshortcutsrc"
      ];
    };
  };

  # The rollback only resets the root subvolume, so scratch data living inside
  # persisted paths outlives it and has to be removed here instead.
  #   - Trash: the home trash is on root, but ~/Downloads and friends are bind
  #     mounts from the persist subvolume (a different st_dev), so deleting from
  #     them goes to a .Trash-1000 at the top of that mount, which never cleared.
  #   - Electron apps keep their caches and logs next to their logins and
  #     settings under ~/.config, so those directories can't simply go unpersisted.
  #   - /persist/home/j-nac/.cache is no longer bind mounted anywhere; this
  #     clears what was left there.
  # `!` limits these to real boots: systemd-tmpfiles-resetup, which runs on
  # nixos-rebuild switch, doesn't pass --boot, and neither does anything run on
  # resume from hibernation.
  systemd.tmpfiles.rules = map (path: "R! \"/persist/home/j-nac/${path}\"") [
    ".cache"
    "*/.Trash-1000"
    ".[!.]*/.Trash-1000"
    ".config/{Code,Slack,discord,obsidian}/{Cache,Code Cache,GPUCache,DawnGraphiteCache,DawnWebGPUCache,logs}"
    ".config/Code/{CachedData,CachedExtensionVSIXs}"
  ];

  # Hibernation. By-UUID rather than /dev/nvme0n1p2: if enumeration ever shifts,
  # a kernel-name resume= fails silently and the hibernated session is lost.
  boot.resumeDevice = "/dev/disk/by-uuid/fc243fb2-2abb-4a9b-a07f-ee008ececf2f";

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  networking.hostName = "nixos";

  # Configure network connections interactively with nmcli or nmtui.
  networking.networkmanager.enable = true;

  time.timeZone = "America/New_York";

  i18n.defaultLocale = "en_US.UTF-8";

  services.xserver.enable = true;
  services.displayManager.sddm.enable = true;
  services.desktopManager.plasma6.enable = true;
  # plasma6 turns this on by default, which installs Akonadi plus KMail (and
  # ktnef, which ships inside the kmail package), Kontact and Merkuro. None of
  # them are used, and with all three off only the bare Akonadi server is left,
  # so disable the whole thing rather than the apps individually.
  programs.kde-pim.enable = false;

  services.printing.enable = true;
  services.printing.drivers = [ pkgs.hplip ];

  # Enable CAC reader
  services.pcscd.enable = true;
  services.pcscd.plugins = [ pkgs.ccid ];

  environment.etc."pkcs11/modules/opensc.module".text = ''
    module: ${pkgs.opensc}/lib/onepin-opensc-pkcs11.so
  '';

  # DoD PKI roots (Root CA 3-6) plus their ID/EMAIL/SW/DERILITY intermediates,
  # converted from DoD's PKCS#7 bundle v5.14 (dl.dod.cyber.mil, unclass-certificates_pkcs7_DoD.zip).
  # .mil servers often don't send their intermediates, so the whole chain goes
  # in, not only the roots. It's kept in the repo because DoD republishes that
  # zip at the same URL, so a fetchurl hash would break on the next release.
  # nixpkgs links NSS's libnssckbi to p11-kit-trust, which means Firefox reads
  # this system store as well. Nothing extra is needed in the browser.
  security.pki.certificateFiles = [ ./cac/dod-certs-v5.14.pem ];

  services.udev.packages = with pkgs; [ picotool openocd stlink probe-rs-tools ];

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  services.libinput.enable = true;

  # Weekly read-verify of the whole device. Scrub works per-device, not per
  # subvolume, so listing "/" alone covers /nix, /persist and /var/log too —
  # naming all four would just scrub the same NVMe four times.
  services.btrfs.autoScrub = {
    enable = true;
    interval = "weekly";
    fileSystems = [ "/" ];
  };

  # clamscan and freshclam were installed with no signature database behind
  # them, so scanning was inert. The updater alone fixes that; the resident
  # daemon stays off deliberately — it would hold ~1G of the 14G of RAM.
  services.clamav.updater.enable = true;

  # ~/OneDrive and ~/.config/onedrive were already persisted, but the packaged
  # user unit ships disabled, so nothing ever synced them.
  services.onedrive.enable = true;

  # Intel/Altera USB-Blaster (incl. Terasic DE23-Lite USB-Blaster III, 09fb:6022).
  # The mode is applied by udev itself on every add event (coldplug at boot or hotplug),
  # independent of any login session, so jtagd can always claim the cable read-write and
  # Quartus shows "DE23-Lite [USB-1]" instead of "USB-Blaster variant [1-1-iface0]".
  # (TAG+="uaccess" was tried first but is unreliable here: logind doesn't grant the ACL
  # at boot/hotplug because the graphical session isn't the seat0 session.)
  # 0660 + GROUP="users" gets the same result as 0666 without world-write.
  # TI XDS110 debug probe on LaunchPads (0451:bef3 app mode, 0451:bef4 bootloader).
  # probe-rs-tools' bundled rules don't list it, so probe-rs saw it as "inaccessible".
  # Its CMSIS-DAP interface is v1 (HID), so probe-rs talks through /dev/hidrawN, which
  # needs its own rule on top of the raw USB node.
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ATTR{idVendor}=="09fb", MODE="0660", GROUP="users"
    SUBSYSTEM=="usb", ATTR{idVendor}=="0451", ATTR{idProduct}=="bef[34]", MODE="0660", GROUP="users"
    KERNEL=="hidraw*", ATTRS{idVendor}=="0451", ATTRS{idProduct}=="bef[34]", MODE="0660", GROUP="users"
  '';

  hardware.graphics.enable = true;
  hardware.bluetooth.enable = true;
  hardware.enableAllFirmware = true;

  # nixos-hardware's legion/16aph8 module enables prime.sync, which keeps the
  # RTX 4060 powered and driving the panel at all times — on battery included.
  # Offload instead: the desktop renders on the AMD 760M and the dGPU reaches
  # D3 when idle. Run GPU work with `nvidia-offload <cmd>`; for Steam titles set
  # the launch option to `nvidia-offload %command%`.
  hardware.nvidia.prime.sync.enable = lib.mkForce false;
  hardware.nvidia.prime.offload = {
    enable = true;
    enableOffloadCmd = true;
  };
  hardware.nvidia.powerManagement.enable = true;
  hardware.nvidia.powerManagement.finegrained = true;

  fonts.packages = with pkgs; [
    vista-fonts
  ];

  users.mutableUsers = false;
  users.users.j-nac = {
    isNormalUser = true;
    extraGroups = [ "wheel" "networkmanager" "podman" "libvirtd" "lp" "scanner" "dialout" ];
    shell = pkgs.zsh;
    # mkpasswd -m sha-512 > j-nac_hash.txt
    hashedPasswordFile = "/persist/etc/nixos-passwords/j-nac_hash.txt";
  };

  home-manager.users.j-nac = { config, pkgs, lib, ... }: {
    imports = [
      "${plasma-manager}/modules"
    ];
    home.packages = with pkgs; [
      onedrive
      keepassxc
      discord
      slack
      ghidra
      gh
      meslo-lgs-nf
      claude-code
      antigravity-cli
      python314
      texliveFull
      ruby
      binutils
      jekyll
      gnumake
      gcc
      gdb
      go
      gef
      wireshark
      nmap
      burpsuite
      uv
      veracrypt
      audacity
      clamav
      clang-tools
      cmake
      kdePackages.qrca
      rustup
      rpi-imager
      ruff
      nodejs_24
      anki-bin
      obsidian
      godot
      prismlauncher
      verilator
      cinny-desktop
      ltspice
      killall
      kicad
      spotify
      quartus-prime-pro
      vlc
      poppler-utils
      opensc
      nssTools
      pcsc-tools        # pcsc_scan: confirms the reader and card are seen
      bulletty
      imagemagick
      ffmpeg
      spotdl
      remmina
      renode
      cliamp
      wordcraft
    ];
    programs = {
      direnv = {
        enable = true;
        nix-direnv.enable = true;
      };
      zsh = {
        enable = true;
        autosuggestion.enable = true;
        syntaxHighlighting.enable = true;

        # ~/.zsh_history sat on the ephemeral root, so history reset on every
        # boot despite SAVEHIST=10000. .local/state is already persisted, and
        # living inside a persisted *directory* sidesteps the atomic-rename
        # that breaks single-file bind mounts (zsh's HIST_SAVE_BY_COPY).
        history.path = "${config.home.homeDirectory}/.local/state/zsh/history";

        shellAliases = {
          # From CS 3410
          
          rv = "docker run -i --init --rm -v \"$PWD\":/root ghcr.io/sampsyo/cs3410-infra";
          rv-debug = "docker run -it --rm --init --name testing --ulimit core=-1 --mount type=bind,source=\"$PWD\"/,target=\"$PWD\"/ -v \"$PWD\":/root ghcr.io/sampsyo/cs3410-infra";
        };

        oh-my-zsh = {
          enable = true;
          theme = "robbyrussell";
          plugins = [ "git" ];
        };

        plugins = [{
          name = "powerlevel10k";
          src = pkgs.zsh-powerlevel10k;
          file = "share/zsh-powerlevel10k/powerlevel10k.zsh-theme";
        }];
        initContent = ''
        [[ ! -f ~/.p10k.zsh ]] || source ~/.p10k.zsh
        '';
      };
      firefox = {
        enable = true;
        nativeMessagingHosts = [ pkgs.kdePackages.plasma-browser-integration ];
        # Firefox ignores /etc/pkcs11/modules, so the CAC module gets registered
        # here instead. Use the onepin build, the same one as the system module:
        # it takes the PIN once for both the auth and signing certificates.
        policies.SecurityDevices.Add."CAC (OpenSC)" =
          "${pkgs.opensc}/lib/onepin-opensc-pkcs11.so";
        profiles.default = {
          name = "default";
          path = "default";
          extensions.packages = with pkgs.nur.repos.rycee.firefox-addons; [
            ublock-origin
            plasma-integration
          ];
        };
        configPath = ".mozilla/firefox";
      };
      vscode = {
        enable = true;

        # Extensions are declared below, but VS Code's auto-update was quietly
        # overriding them: it fetched each one from the marketplace into
        # ~/.vscode/extensions/<id>-<version>/ and pointed itself there, leaving
        # the nix symlink unused. Every one of the 15 marketplace copies
        # duplicated an extension nix already provided — 1.2 GB, persisted to
        # /persist, and the declared versions were not what was actually running.
        # Nix owns the VS Code binary too, so neither update path is wanted.
        profiles.default.enableUpdateCheck = false;
        profiles.default.enableExtensionUpdateCheck = false;

        profiles.default.userSettings = {
          # enableExtensionUpdateCheck only stops the check; this stops the
          # install that follows it.
          "extensions.autoUpdate" = false;

          "editor.fontFamily" = "'MesloLGS NF', monospace";
          "workbench.iconTheme" = "material-icon-theme";
          "git.enableSmartCommit" = true;
          "editor.wordWrap" = "bounded";
          "C_Cpp.intelliSenseEngine" = "disabled";
          "git.confirmSync" = false;
          "git.autofetch" = true;
          "dev.containers.dockerPath" = "podman";

          # Workspace trust never survives a restart here. VS Code keeps the
          # trusted-folder list in globalStorage/state.vscdb under
          # content.trust.model.key, and that key is simply never written — the
          # store itself persists fine (it is a bind mount from /persist and
          # other keys in the same DB do survive). So every window comes back in
          # Restricted Mode, which is what the other two symptoms were:
          #   - the built-in git extension declares untrustedWorkspaces.supported
          #     = false, so it does not load and Source Control tracks nothing;
          #   - extension-contributed TextMate grammars are disabled, so Nix,
          #     Verilog, proto and TOML files render without highlighting.
          # A single-user machine whose settings.json is a read-only store
          # symlink gains nothing from the trust gate, so turn it off outright.
          "security.workspace.trust.enabled" = false;
          "security.workspace.trust.untrustedFiles" = "open";
          "security.workspace.trust.banner" = "never";
          "security.workspace.trust.startupPrompt" = "never";

          # Folders opened below a repo root (OneDrive/School/... lives inside
          # one) otherwise prompt on every open and stay untracked until answered.
          "git.openRepositoryInParentFolders" = "always";
          "[python]" = {
            "editor.defaultFormatter" = "charliermarsh.ruff";
            "editor.formatOnSave" = true;
            "editor.codeActionsOnSave" = {
              "source.fixAll" = "explicit";
              "source.organizeImports" = "explicit";
            };
          };
          "python.analysis.typeCheckingMode" = "standard";
          "[rust]" = {
            "editor.defaultFormatter" = "rust-lang.rust-analyzer";
            "editor.formatOnSave" = true;
          };
          # C/C++ formatting is clangd's, not cpptools'. cpptools only registers
          # its clang-format document formatter from inside LanguageServer
          # .activate(), and activate() is skipped outright when
          # C_Cpp.intelliSenseEngine is "disabled" (set above, because clangd
          # owns IntelliSense here). So naming ms-vscode.cpptools as the
          # defaultFormatter pointed at a provider that is never registered and
          # format-on-save silently did nothing. C_Cpp.clang_format_* settings
          # are dead for the same reason; --fallback-style replaces them.
          #
          # clangd formats with clang-format: a .clang-format file in or above
          # the source tree wins, and files without one get Google style.
          "clangd.path" = "${pkgs.clang-tools}/bin/clangd";
          "clangd.arguments" = [ "--fallback-style=Google" ];
          # The extension otherwise offers to download its own clangd release
          # into ~/.config/Code, the same out-of-band update path already turned
          # off for extensions above.
          "clangd.checkUpdates" = false;
          "[c]" = {
            "editor.defaultFormatter" = "llvm-vs-code-extensions.vscode-clangd";
            "editor.formatOnSave" = true;
          };
          "[cpp]" = {
            "editor.defaultFormatter" = "llvm-vs-code-extensions.vscode-clangd";
            "editor.formatOnSave" = true;
          };
          "[markdown]" = {
            "editor.defaultFormatter" = "davidanson.vscode-markdownlint";
            "editor.formatOnSave" = true;
            "editor.codeActionsOnSave" = {
              "source.fixAll.markdownlint" = "explicit";
            };
          };
          "ruff.organizeImports" = true;
          "errorLens.enabledDiagnosticLevels" = [
            "error"
            "warning"
          ];
          "rust-analyzer.check.command" = "clippy";
          "rust-analyzer.checkOnSave.enable" = false;
          "chat.disableAIFeatures" = true;
        };
        profiles.default.extensions = with pkgs.vscode-extensions; [
          ms-python.python
          ms-vscode.cpptools
          ritwickdey.liveserver
          eamodio.gitlens
          pkief.material-icon-theme
          ms-vscode-remote.remote-ssh
          golang.go
          streetsidesoftware.code-spell-checker
          donjayamanne.githistory
          llvm-vs-code-extensions.vscode-clangd
          ms-vscode.hexeditor
          james-yu.latex-workshop
          yzhang.markdown-all-in-one
          davidanson.vscode-markdownlint
          zxh404.vscode-proto3 # Already deprecated but this was the only one it would let me install
          jnoortheen.nix-ide
          ms-azuretools.vscode-containers
          ms-vscode.cmake-tools
          rust-lang.rust-analyzer
          usernamehw.errorlens
          charliermarsh.ruff
          anthropic.claude-code
          ms-python.vscode-pylance
          vadimcn.vscode-lldb
          tamasfe.even-better-toml
          gruntfuggly.todo-tree
          mshr-h.veriloghdl
          zhwu95.riscv
          ms-vscode-remote.remote-containers
          mkhl.direnv
        ];
      };
      git = {
        enable = true;
        settings.user.name = "j-nac";
        settings.user.email = "jnac8080@gmail.com";
        lfs.enable = true;
      };
      ssh = {
        enable = true;
        enableDefaultConfig = false;
        settings = {
          "cornell-ece-linux" = {
            hostname = "ecelinux-16.ece.cornell.edu";
            user = "jn567";
          };
        };
      };
      plasma = {
        enable = true;
        workspace = {
          lookAndFeel = "org.kde.breezedark.desktop";
          colorScheme = "BreezeDark";
        };
        input.touchpads = [{
            name = "FOCA0001:00 2808:0106 Touchpad";
            vendorId = "2808";
            productId = "0106";
            naturalScroll = true;
            tapToClick = true;
        }];
        panels = [{
          location = "bottom";
          height = 44;
          lengthMode = "fit";
          hiding = "dodgewindows";

          widgets = [
            "org.kde.plasma.kickoff"
            "org.kde.plasma.icontasks"
            "org.kde.plasma.marginsseparator"
            "org.kde.plasma.systemtray"
            "org.kde.plasma.digitalclock"
          ];
        }];
      };
      fzf = {
        enable = true;
        enableZshIntegration = true;
      };
    };

    # VS Code rewrites its own settings.json at startup — the settings editor
    # persists changes there, and extensions write their own keys back into it.
    # home-manager normally exposes the file as a symlink into the nix store, so
    # every launch failed with
    #   Unable to write file 'vscode-userdata:/home/j-nac/.config/Code/User/settings.json'
    #   (EROFS: read-only file system)
    # Drop that symlink and lay down a real, writable file with the same
    # contents instead. `.source` is still the store path the vscode module
    # generated, so the settings declared above (plus the update.mode /
    # extensions.autoCheckUpdates keys the module merges in for
    # enableUpdateCheck) remain the single source of truth — nixos-rebuild just
    # copies them over whatever VS Code wrote in the meantime.
    home.file."${config.xdg.configHome}/Code/User/settings.json".enable =
      lib.mkForce false;
    home.activation.vscodeWritableSettings =
      lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        run mkdir -p ${lib.escapeShellArg "${config.xdg.configHome}/Code/User"}
        run rm -f ${lib.escapeShellArg "${config.xdg.configHome}/Code/User/settings.json"}
        run install -m 0644 \
          ${config.home.file."${config.xdg.configHome}/Code/User/settings.json".source} \
          ${lib.escapeShellArg "${config.xdg.configHome}/Code/User/settings.json"}
      '';
    # gpg-agent is on (for SSH), and its scdaemon ships an internal CCID
    # driver that claims the USB reader directly. After any gpg call it holds
    # the reader, pcscd can't open it, and OpenSC/Firefox report "no reader".
    # Send scdaemon through pcscd instead, in shared mode.
    home.file.".gnupg/scdaemon.conf".text = ''
      disable-ccid
      pcsc-shared
    '';
    home.sessionPath = [ "$HOME/.cargo/bin" ];
    home.stateVersion = "25.11";
  };

  programs.zsh.enable = true;
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
    dedicatedServer.openFirewall = true;
  };
  programs.gamemode.enable = true;

  programs.gnupg.agent = {
    enable = true;
    enableSSHSupport = true;
    # pinentry-curses has no terminal to draw in when signing is triggered from
    # a GUI app, so the prompt never appears.
    pinentryPackage = pkgs.pinentry-qt;
  };

  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [
    stdenv.cc.cc
    libgcc

    zlib
    gfortran.cc.lib

    alsa-lib
    libjack2
    portaudio
    libsndfile

    openssl
    curl
    expat
  ];

  virtualisation = {
    containers.enable = true;
    podman = {
      enable = true;
      dockerCompat = true;
      defaultNetwork.settings.dns_enabled = true;
    };
    libvirtd = {
      enable = true;
      qemu.vhostUserPackages = with pkgs; [ virtiofsd ];
    };
  };

  programs.virt-manager.enable = true;

  environment.systemPackages = with pkgs; [
    vim
    wget
    kdePackages.plasma-browser-integration
    docker-compose
  ];
  # auto-optimise-store deduplicates but never deletes, so without a GC timer
  # the store only grows (it had reached 74G on a 66%-full disk).
  nix.settings.auto-optimise-store = true;
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  # Do NOT change stateVersion after initial install — it controls app data compatibility.
  system.stateVersion = "25.11";
}
