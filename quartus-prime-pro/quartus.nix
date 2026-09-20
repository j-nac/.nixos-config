{
  stdenv,
  lib,
  unstick,
  requireFile,
  unzip,
  withQuesta ? true,
  supportedDevices ? [
    "Agilex 3"
  ],
}:

let
  deviceIds = {
    "Agilex 3" = "agilex3";
    "Agilex 5" = "agilex5";
    "Agilex 7" = "agilex7";
    "Stratix 10" = "stratix10";
    "Arria 10" = "arria10";
    "Cyclone 10 GX" = "cyclone10gx";
  };

  supportedDeviceIds =
    assert lib.assertMsg (lib.all (
      name: lib.hasAttr name deviceIds
    ) supportedDevices) "Supported devices are: ${lib.concatStringsSep ", " (lib.attrNames deviceIds)}";
    lib.listToAttrs (
      map (name: {
        inherit name;
        value = deviceIds.${name};
      }) supportedDevices
    );

  unsupportedDeviceIds = lib.removeAttrs deviceIds (lib.attrNames supportedDeviceIds);

  agilexFamilies = [ "Agilex 3" "Agilex 5" "Agilex 7" ];
  needsAgilexCommon = lib.any (d: lib.elem d supportedDevices) agilexFamilies;

  version = "26.1.0.110";

  # These used to be fetched straight off Intel's CDN. As of 2026-09 that whole
  # host is behind Akamai bot protection: every path under
  # downloads.intel.com/akdlm/software/acdsinst — including the Quartus *Lite*
  # URLs nixpkgs itself still points at — answers "Access Denied" to anything
  # that isn't a real browser, and download.altera.com does the same. So the
  # files have to be fetched by hand once and imported into the store.
  #
  # ./import-installers.sh does the import and pins each one with a GC root, so
  # a `nix-collect-garbage` can't throw away 18 GB that can no longer be
  # re-downloaded — which is how this broke in the first place.
  downloadPage = "https://www.altera.com/downloads/fpga-development-tools/quartus-prime-pro-edition-design-software-version-26-1-linux";

  # Returns { name, src } — name tracked separately because builtins.baseNameOf on a
  # requireFile derivation yields the hash-prefixed store basename, not the filename.
  fetchPkg = name: hash: {
    inherit name;
    src = requireFile {
      inherit name hash;
      message = ''
        Quartus Prime Pro installers can no longer be downloaded automatically:
        Altera/Intel put the download CDN behind bot protection, so fetchurl
        gets a 403 for every file.

        Download ${name} yourself, from the "Individual Files" tab of
          ${downloadPage}
        (an Altera account is required), then import every installer at once with

          ./quartus-prime-pro/import-installers.sh ~/Downloads

        which runs `nix-store --add-fixed sha256` on each file and registers a GC
        root for it under /nix/var/nix/gcroots/quartus-prime-pro.
      '';
    };
  };

  # SHA-256 hashes for device component .qdz files. Add entries here for new devices.
  deviceFileHashes = {
    "agilex3" = "sha256-XSaV+NbeEYh5CMWnUqvz0cW3PaKhdzXAz8GdoA/cgi4=";
    # "agilex5" = "sha256-...";
    # "agilex7" = "sha256-...";
    # "stratix10" = "sha256-...";
    # "arria10" = "sha256-...";
    # "cyclone10gx" = "sha256-...";
  };

  installers = [
    (fetchPkg "QuartusProSetup-${version}-linux.run"
      "sha256-hE8qbaRDCvEDlpbz0Stmn9WBPgPuJr0flN3Inx03RjI=")
    (fetchPkg "QuartusProDriversSetup-${version}-linux.run"
      "sha256-HfIZAJoy33eNiIV/L8d8KDKHwVLmM05cSCnAXNcbLUY=")
  ] ++ lib.optional withQuesta
    (fetchPkg "QuestaSetup-${version}-linux.run"
      "sha256-79ZqW7CRTWqzm+VqKAJbbzJnBKfRA19uzQRIBj19aoo=");

  # All .qdz files. This one list serves both passes below:
  #
  #  1. Copied into $TEMP for the main installer — agilex_common must be present
  #     there or the installer writes an empty quartus.cnf.
  #  2. Unzipped directly into $out afterwards, because the main installer
  #     silently ignores agilex_common despite it being in $TEMP, and does not
  #     extract part2's devices/programmer/ (pgm_dev_info.pcf etc.) into
  #     $out/devices/ either.
  #
  # The two lists used to be spelled out separately and were identical; keeping
  # one avoids them drifting when a device is added to deviceFileHashes.
  components = [
    (fetchPkg "QuartusProSetup-part2-${version}.qdz"
      "sha256-fQDStWkoq4+CJsWefckZaofm603w217GefFyELMhUrs=")
  ]
  ++ lib.optional needsAgilexCommon
      (fetchPkg "agilex_common-${version}.qdz"
        "sha256-iP/AwGnSVpUFk3pqp6r920ldHQnmBaZY5SWf8XpPtAM=")
  ++ map (
    id:
    assert lib.assertMsg (lib.hasAttr id deviceFileHashes)
      "No hash for device '${id}' — add it to deviceFileHashes in quartus.nix";
    fetchPkg "${id}-${version}.qdz" deviceFileHashes.${id}
  ) (lib.attrValues supportedDeviceIds);

in
stdenv.mkDerivation {
  inherit version;
  pname = "quartus-prime-pro-unwrapped";

  nativeBuildInputs = [ unstick ];

  buildCommand =
    let
      copyInstaller = pkg: ''
        cp ${pkg.src} $TEMP/${pkg.name}
        chmod u+w,+x $TEMP/${pkg.name}
        patchelf --interpreter $(cat $NIX_CC/nix-support/dynamic-linker) $TEMP/${pkg.name}
      '';
      copyComponent = pkg: "cp -n ${pkg.src} $TEMP/${pkg.name}";
      disabledComponents = [
        "quartus_help"
        "quartus_update"
        "questa_fe"
      ]
      ++ lib.optional (!withQuesta) "questa"
      ++ lib.attrValues unsupportedDeviceIds;
    in
    ''
      echo "setting up installer..."
      ${lib.concatMapStringsSep "\n" copyInstaller installers}
      ${lib.concatMapStringsSep "\n" copyComponent components}

      echo "running main installer..."
      unstick $TEMP/QuartusProSetup-${version}-linux.run \
        --disable-components ${lib.concatStringsSep "," disabledComponents} \
        --mode unattended --installdir $out --accept_eula 1

      echo "extracting device support..."
      # .qdz files are plain ZIP archives. The main installer silently ignores agilex_common,
      # so we extract device packages directly. -n skips files already installed by the main
      # installer so only genuinely missing files are added.
      # Note: unzip must NOT be in PATH when the main installer runs — if it is, the installer
      # detects it and changes behavior, writing an empty quartus.cnf. Use the full store path.
      chmod -R u+w $out/devices/
      ${lib.concatMapStringsSep "\n" (pkg: "${unzip}/bin/unzip -n ${pkg.src} -d $out") components}

      echo "cleaning up..."
      rm -rf $out/logs
      # uninstall/ is intentionally kept: Quartus tries to create it at startup
      # and will crash if the directory doesn't exist in its (read-only) store path

      substituteInPlace $out/quartus/adm/qenv.sh \
        --replace-quiet 'grep sse /proc/cpuinfo > /dev/null 2>&1' ':'

      # The main installer leaves agilex_common_installed=0 even though we extracted
      # the files above. Fix the tracker so Quartus doesn't show the Install Devices wizard.
      substituteInPlace $out/uninstall/quartus.cnf \
        --replace-fail 'agilex_common_installed=0' 'agilex_common_installed=1'
    '';

  meta = {
    homepage = "https://www.altera.com/products/development-tools/quartus";
    description = "FPGA design and simulation software (Pro Edition)";
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    license = lib.licenses.unfree;
    platforms = [ "x86_64-linux" ];
  };
}
