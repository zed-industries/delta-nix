{
  description = "The official Delta Linux binary distribution, packaged for Nix";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
      lib = nixpkgs.lib;
      # Maps each stable version to its per-system archive URL and hash.
      releases = builtins.fromJSON (builtins.readFile ./releases.json);
      releasesFor = system: lib.filterAttrs (_: release: release ? ${system}) releases;
      latestVersionFor =
        system:
        lib.last (
          builtins.sort (left: right: builtins.compareVersions left right < 0) (
            builtins.attrNames (releasesFor system)
          )
        );
      hasRelease = system: releasesFor system != { };

      runtimeLibsFor =
        pkgs: with pkgs; [
          stdenv.cc.cc.lib
          vulkan-loader
          libglvnd
          # Window-system libraries are also loaded dynamically.
          wayland
          libxkbcommon
          libx11
          libxcb
          libxcb-util
          libxcb-cursor
          libxcb-image
          libxcb-keysyms
          libxcb-render-util
          libxcb-wm
          libxcursor
          libxrandr
          libxi
          libxext
          libxrender
          libxfixes
          fontconfig
          freetype
          openssl
          zlib
          alsa-lib
        ];

      mkDelta =
        pkgs: version: asset:
        let
          runtimeLibraryPath = lib.makeLibraryPath (runtimeLibsFor pkgs);
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "delta";
          inherit version;

          src = pkgs.fetchurl {
            inherit (asset) url hash;
          };

          nativeBuildInputs = with pkgs; [
            makeWrapper
            patchelf
          ];

          dontConfigure = true;
          dontBuild = true;
          dontStrip = true;
          # Generic fixup would shrink RPATHs needed by dlopen'd libraries.
          dontPatchELF = true;

          installPhase = ''
            runHook preInstall

            appDir="$out/opt/delta"
            mkdir -p "$appDir" "$out/bin" "$out/share/applications"
            cp -a . "$appDir/"
            chmod -R u+w "$appDir"

            # Nixpkgs' builds embed the matching xkeyboard-config store path;
            # the bundled builds expect /usr/share/X11/xkb.
            rm "$appDir/lib/libxkbcommon.so.0" "$appDir/lib/libxkbcommon-x11.so.0"

            # Keep the shipped libc++, libc++abi, and libunwind ahead of Nix libs.
            rpath="$appDir/lib:${runtimeLibraryPath}:\$ORIGIN/../lib:\$ORIGIN"
            find "$appDir" -type f \( -perm -0100 -o -name '*.so' -o -name '*.so.*' \) -print0 |
            while IFS= read -r -d "" elf; do
              if patchelf --print-rpath "$elf" >/dev/null 2>&1; then
                patchelf --set-rpath "$rpath" "$elf"
                if patchelf --print-interpreter "$elf" >/dev/null 2>&1; then
                  patchelf --set-interpreter "${pkgs.stdenv.cc.bintools.dynamicLinker}" "$elf"
                fi
              fi
            done

            # Transitive dlopen calls (including the Vulkan ICD chain) also
            # need LD_LIBRARY_PATH, not only the executable's RPATH.
            makeWrapper "$appDir/bin/delta" "$out/bin/delta" \
              --prefix LD_LIBRARY_PATH : "$appDir/lib:${runtimeLibraryPath}" \
              --set DELTA_UPDATE_EXPLANATION \
                "Delta is managed by Nix; update your flake input to install a newer release."
            if [ -x "$appDir/bin/delta-app" ]; then
              makeWrapper "$appDir/bin/delta-app" "$out/bin/delta-app" \
                --prefix LD_LIBRARY_PATH : "$appDir/lib:${runtimeLibraryPath}" \
                --set DELTA_UPDATE_EXPLANATION \
                  "Delta is managed by Nix; update your flake input to install a newer release."
            fi

            cp -a "$appDir/share/icons" "$out/share/icons"
            # Route legacy app entries through the CLI so URLs reach the app.
            # CLI entries already carry the arguments appropriate to their release.
            for desktopFile in "$appDir"/share/applications/*.desktop; do
              output="$out/share/applications/$(basename "$desktopFile")"
              if grep -q '^Exec=delta-app ' "$desktopFile"; then
                substitute "$desktopFile" "$output" \
                  --replace-fail "Exec=delta-app " "Exec=$out/bin/delta open "
              else
                substitute "$desktopFile" "$output" \
                  --replace-fail "Exec=delta " "Exec=$out/bin/delta "
              fi
            done

            runHook postInstall
          '';

          doInstallCheck = true;
          installCheckPhase = ''
            runHook preInstallCheck

            ${pkgs.desktop-file-utils}/bin/desktop-file-validate \
              "$out/share/applications/"*.desktop
            grep -F "DELTA_UPDATE_EXPLANATION" "$out/bin/delta"
            if [ -x "$out/bin/delta-app" ]; then
              grep -F "DELTA_UPDATE_EXPLANATION" "$out/bin/delta-app"
              for desktopFile in "$out"/share/applications/*.desktop; do
                grep -Fx "Exec=$out/bin/delta open %U" "$desktopFile"
              done
            fi
            find "$out/opt/delta" -type f \( -perm -0100 -o -name '*.so' -o -name '*.so.*' \) -print0 |
            while IFS= read -r -d "" elf; do
              if patchelf --print-rpath "$elf" >/dev/null 2>&1; then
                ${pkgs.glibc.bin}/bin/ldd "$elf"
              fi
            done | tee ldd.log
            if grep -q 'not found' ldd.log; then
              echo "unresolved shared-library dependencies remain" >&2
              exit 1
            fi
            grep -F "${lib.getLib pkgs.libxkbcommon}/lib/libxkbcommon.so.0" ldd.log
            grep -F "${lib.getLib pkgs.libxkbcommon}/lib/libxkbcommon-x11.so.0" ldd.log

            runHook postInstallCheck
          '';

          meta = {
            description = "Delta, the AI coding assistant";
            homepage = "https://delta.dev";
            license = lib.licenses.unfree;
            platforms = supportedSystems;
            mainProgram = "delta";
          };
        };
    in
    {
      packages = forAllSystems (
        system:
        lib.optionalAttrs (hasRelease system) (
          let
            pkgs = import nixpkgs {
              inherit system;
              config.allowUnfree = true;
            };
            releasePackages = lib.mapAttrs (
              version: release: mkDelta pkgs version release.${system}
            ) (releasesFor system);
            delta = releasePackages.${latestVersionFor system};
          in
          releasePackages
          // {
            inherit delta;
            default = delta;
            latest = delta;
          }
        )
      );

      apps = forAllSystems (
        system:
        lib.optionalAttrs (hasRelease system) (
          let
            delta = {
              type = "app";
              program = lib.getExe self.packages.${system}.delta;
              meta.description = "Run Delta";
            };
          in
          {
            inherit delta;
            default = delta;
          }
        )
      );

      checks = forAllSystems (
        system:
        lib.optionalAttrs (hasRelease system) {
          inherit (self.packages.${system}) delta;
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              patchelf
              binutils
              file
              pax-utils
              strace
              gdb
            ];
          };
        }
      );
    };
}
