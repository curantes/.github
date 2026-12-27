{
  description = "Shared GitHub settings and Renovate preset: dev shell and checks";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # What the checks run, in the dev shell too.
      tools = pkgs: [
        pkgs.actionlint
        pkgs.bats
        pkgs.jq
        pkgs.renovate
        pkgs.shellcheck
        pkgs.zizmor
      ];
    in
    {
      # No shellHook: direnv would run it on the host. gh comes from the host.
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShellNoCC { packages = tools pkgs; };
      });

      # Run by `nix flake check`. No network, and only files git tracks.
      checks = forAllSystems (pkgs: {
        default = pkgs.runCommand "check" { nativeBuildInputs = tools pkgs; } ''
          cp -r ${self} src
          chmod -R u+w src
          cd src
          # actionlint looks for a .git to find the repository.
          mkdir .git
          shellcheck scripts/*.sh test/gh
          actionlint
          # Leaves out the audits that ask GitHub: no network. Strict, or
          # it skips a workflow it can't parse and still passes.
          zizmor --offline --no-progress --strict-collection .github/workflows
          # Doesn't check that the presets in `extends` exist: no network.
          HOME=$TMPDIR renovate-config-validator --strict --no-global \
            renovate.json renovate-config.json
          scripts=(scripts/repo-settings.sh test/gh)
          # The build sandbox has no /usr/bin/env.
          substituteInPlace "''${scripts[@]}" \
            --replace-fail '#!/usr/bin/env bash' '#!${pkgs.runtimeShell}'
          # Validates config/ too.
          bats test
          touch $out
        '';
      });
    };
}
