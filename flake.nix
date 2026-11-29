{
  description = "Pure Elixir client for the UNO Remote Protocol";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      forAllSystems =
        f:
        lib.genAttrs [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (
          system:
          let
            pkgs = nixpkgs.legacyPackages.${system};
          in
          f {
            inherit pkgs;
            beam = pkgs.beam_minimal.packages.erlang_29;
          }
        );
      mixTools = beam: [
        beam.erlang
        beam.elixir_1_20
        beam.hex
        beam.rebar3
      ];
    in
    {
      packages = forAllSystems (
        { pkgs, beam }:
        {
          release = pkgs.writeShellApplication {
            name = "release";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.gawk
              pkgs.git
              pkgs.gnugrep
              pkgs.gnused
            ];
            text = ''
              version=$(tr -d '[:space:]' < VERSION)
              IFS=. read -r major minor patch <<< "$version"
              case ''${1:-} in
                major) next="$((major + 1)).0.0" ;;
                minor) next="$major.$((minor + 1)).0" ;;
                patch) next="$major.$minor.$((patch + 1))" ;;
                *) echo "usage: release major|minor|patch" >&2 && exit 1 ;;
              esac
              git fetch --quiet origin main
              if [ "$(git branch --show-current)" != main ] ||
                [ -n "$(git status --porcelain --untracked-files=no)" ] ||
                [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
                echo "release from a clean main that matches origin/main" >&2
                exit 1
              fi
              awk '/^## \[Unreleased\]/ { open = 1; next } /^## / { exit } open && NF { found = 1 } END { exit !found }' CHANGELOG.md ||
                { echo "CHANGELOG.md has nothing under [Unreleased]" >&2 && exit 1; }
              sed --in-place "s/^## \[Unreleased\]$/## [Unreleased]\n\n## [v$next] - $(date -u +%F)/" CHANGELOG.md
              grep --fixed-strings --quiet "## [v$next]" CHANGELOG.md ||
                { echo "failed to update CHANGELOG.md" >&2 && exit 1; }
              printf '%s\n' "$next" > VERSION
              git commit --quiet VERSION CHANGELOG.md --message "Release v$next"
              git push origin main
            '';
          };
          publish = pkgs.writeShellApplication {
            name = "publish";
            runtimeInputs = [
              beam.erlang
              beam.elixir_1_20
              pkgs.coreutils
              pkgs.gh
              pkgs.git
              pkgs.gnugrep
            ];
            runtimeEnv = {
              ERL_LIBS = "${beam.hex}/lib/erlang/lib";
              MIX_REBAR3 = "${beam.rebar3}/bin/rebar3";
            };
            text = ''
              version=$(tr -d '[:space:]' < VERSION)
              grep --fixed-strings --quiet "## [v$version]" CHANGELOG.md
              mix deps.get
              mix hex.audit
              mix hex.publish --yes
              gh release create "v$version" --target "$(git rev-parse HEAD)" --generate-notes
            '';
          };
          soffice = pkgs.writeShellApplication {
            name = "soffice";
            runtimeEnv.FONTCONFIG_FILE = pkgs.makeFontsConf {
              fontDirectories = [
                pkgs.liberation_ttf
                pkgs.carlito
              ];
            };
            text = ''
              port="''${PORT:-2002}"
              tmp="''${TMPDIR:-/tmp}"
              exec ${
                if pkgs.stdenv.hostPlatform.isDarwin then pkgs.libreoffice-bin else pkgs.libreoffice
              }/bin/soffice --headless --norestore --nologo \
                "-env:UserInstallation=file://''${tmp%/}/urp-soffice-$port" \
                "--accept=socket,host=127.0.0.1,port=$port,tcpNoDelay=1;urp;"
            '';
          };
        }
      );

      checks = forAllSystems (
        { pkgs, beam }:
        let
          deps = beam.fetchMixDeps {
            pname = "urp-deps";
            version = "locked";
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./mix.exs
                ./mix.lock
              ];
            };
            mixEnv = "";
            hash = "sha256-t2LyniPT6E77gm+ZYrVnYsYIGoauOw4lNbRqjtHvSgs=";
          };
          mix =
            {
              name,
              env ? "test",
              inputs ? [ ],
              files ? [ ],
              setup ? "cp --recursive --no-preserve=mode ${compiled.${env}}/. .",
              command,
              output ? "touch $out",
            }:
            pkgs.runCommand name
              {
                src = lib.fileset.toSource {
                  root = ./.;
                  fileset = lib.fileset.unions (
                    [
                      ./mix.exs
                      ./mix.lock
                    ]
                    ++ files
                  );
                };
                nativeBuildInputs = mixTools beam ++ inputs;
                MIX_ENV = env;
                MIX_REBAR3 = "${beam.rebar3}/bin/rebar3";
                HEX_OFFLINE = 1;
              }
              ''
                cp --recursive --no-preserve=mode "$src"/. .
                export HOME=$TMPDIR MIX_DEPS_PATH=$PWD/deps
                ${setup}
                runHook preCheck
                ${command}
                runHook postCheck
                ${output}
              '';
          compiled = lib.genAttrs [ "dev" "test" ] (
            env:
            mix {
              name = "deps-${env}";
              inherit env;
              setup = "cp --recursive --no-preserve=mode ${deps} deps";
              command = "mix deps.compile --no-deps-check";
              output = ''
                mkdir "$out"
                cp --recursive deps _build "$out"
              '';
            }
          );
          sofficeTestHook = pkgs.makeSetupHook {
            name = "soffice-test-hook";
            substitutions.soffice = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.soffice;
          } ./nix/soffice-test-hook.sh;
          plt = mix {
            name = "plt";
            env = "dev";
            command = "mix dialyzer --plt";
            output = ''
              mkdir "$out"
              cp _build/plts/*.plt "$out"
            '';
          };
        in
        {
          lint = mix {
            name = "lint";
            files = [
              ./.formatter.exs
              ./VERSION
              ./README.md
              ./PERFORMANCE.md
              ./CHANGELOG.md
              ./LICENSE
              ./benchmarks
              ./lib
              ./test
            ];
            command = ''
              mix format --check-formatted
              mix compile --warnings-as-errors
              mix deps.unlock --check-unused
              mix xref graph --format cycles --label compile-connected --fail-above 0
              mix test --warnings-as-errors
              mix hex.build --unpack -o "$TMPDIR/hex-pkg"
            '';
          };
          integration = mix {
            name = "integration";
            inputs = [ sofficeTestHook ];
            files = [
              ./lib
              ./test
            ];
            command = "mix test --warnings-as-errors --only integration";
          };
          docs = mix {
            name = "docs";
            env = "dev";
            files = [
              ./VERSION
              ./lib
              ./README.md
              ./PERFORMANCE.md
              ./CHANGELOG.md
              ./LICENSE
            ];
            command = "mix docs --warnings-as-errors";
          };
          dialyzer = mix {
            name = "dialyzer";
            env = "dev";
            files = [ ./lib ];
            command = ''
              mkdir _build/plts
              cp --no-preserve=mode ${plt}/* _build/plts
              mix dialyzer --no-check
            '';
          };
          nixfmt =
            pkgs.runCommand "nixfmt"
              {
                nativeBuildInputs = [ pkgs.nixfmt ];
              }
              ''
                nixfmt --check ${./flake.nix}
                touch "$out"
              '';
        }
      );

      formatter = forAllSystems ({ pkgs, ... }: pkgs.nixfmt-tree);

      devShells = forAllSystems (
        { pkgs, beam }:
        {
          default = pkgs.mkShell {
            packages = mixTools beam ++ [
              pkgs.gh
              pkgs.nixfmt
              self.packages.${pkgs.stdenv.hostPlatform.system}.soffice
            ];
            MIX_REBAR3 = "${beam.rebar3}/bin/rebar3";
          };
        }
      );
    };
}
