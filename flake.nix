{
  description = "An empty flake template that you can adapt to your own environment";

  # Flake inputs
  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable"; # unstable Nixpkgs

  # Flake outputs
  outputs =
    { self, ... }@inputs:

    let
      # The systems supported for this flake
      supportedSystems = [
        "x86_64-linux" # 64-bit Intel/AMD Linux
        "aarch64-linux" # 64-bit ARM Linux
      ];

      overlayRiscv =
        final: prev: {
          pkgsCross =
            prev.pkgsCross // {
              riscv64-embedded =
                let
                  crossPrev = prev.pkgsCross.riscv64-embedded;
                in
                crossPrev
                // {
                  riscv-pk = crossPrev.riscv-pk.overrideAttrs (
                    old:
                    {
                      configureFlags =
                        (old.configureFlags or [])
                        ++ [
                          "CFLAGS=-fno-pie"
                          "LDFLAGS=-no-pie"
                        ];
                    }
                  );
                };
            };
        };

      # Helper to provide system-specific attributes
      forEachSupportedSystem =
        f:
        inputs.nixpkgs.lib.genAttrs supportedSystems (
          system:
          let
            pkgs =
              import inputs.nixpkgs {
                inherit system;
                overlays = [ overlayRiscv ];
              };
          in
          f { inherit pkgs; }
        );
    in
    {
      devShells = forEachSupportedSystem (
        { pkgs }:
        let
          cross = pkgs.pkgsCross.riscv64-embedded;
          crossToolchain = cross.buildPackages;
          riscvPk = cross.riscv-pk;
          spikePkg = pkgs.spike.overrideAttrs (_: {
            doInstallCheck = false;
          });
          riscvUnknownElfGcc = pkgs.writeShellScriptBin "riscv64-unknown-elf-gcc" ''
            exec ${crossToolchain.gcc}/bin/riscv64-none-elf-gcc "$@"
          '';
        in
        {
          default = pkgs.mkShell {
            # The Nix packages provided in the environment
            packages = [
              crossToolchain.binutils
              crossToolchain.gcc
              riscvUnknownElfGcc
              spikePkg
              riscvPk
              pkgs.dtc
            ];

            # Set any environment variables for your dev shell
            env = {
              OB_RISCV_ASSEMBLER = "riscv64-unknown-elf-gcc";
              OB_RISCV_SPIKE = "spike";
              OB_RISCV_PROXY_KERNEL = "${riscvPk}/bin/pk";
            };

            # Add any shell logic you want executed any time the environment is activated
            shellHook = ''
              echo "ob-riscv dev shell ready: riscv64-unknown-elf toolchain + spike"
            '';
          };
        }
      );
    };
}
