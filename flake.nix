{
  description = "A Nix flake for NetSuite's SuiteCloud CLI";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
          config.allowUnfree = true;
        };
        lib = pkgs.lib;

        suitecloud-cli = pkgs.buildNpmPackage rec {
          pname = "@oracle/suitecloud-cli";
          version = "4.1.1";

          nodejs = pkgs.nodejs_24;

          src = pkgs.fetchurl {
            url = "https://registry.npmjs.org/@oracle/suitecloud-cli/-/suitecloud-cli-${version}.tgz";
            sha256 = "sha256-aEwA5lbukLbo3u3NMr6hB7hq7XXC+HyJs3ihVa+7D3s=";
          };

          npmDepsHash = "sha256-YT+qVpGQsUGiZg5SZn4NjzR7a6o1Gj+YtZgCB+Y1Yec=";

          makeCacheWritable = true;
          npmFlags = [ "--ignore-scripts" ];

          # The postinstall script, which downloads the JAR, is incompatible with Nix.
          # @oracle/suitecloud-sdk-core is a private bundled dependency inside the tarball;
          # save it before `npm ci` wipes node_modules and restore it in postInstall.
          postPatch = ''
            mv node_modules/@oracle/suitecloud-sdk-core ../suitecloud-sdk-core-bundled

            cp ${./package-lock.json} ./package-lock.json

            ${pkgs.jq}/bin/jq 'del(.scripts.postinstall, .dependencies["@oracle/suitecloud-sdk-core"], .bundleDependencies)' package.json > package.json.tmp
            mv package.json.tmp package.json
          '';

          postInstall = ''
            mkdir -p $out/lib/node_modules/@oracle/suitecloud-cli/node_modules/@oracle
            cp -r ../suitecloud-sdk-core-bundled $out/lib/node_modules/@oracle/suitecloud-cli/node_modules/@oracle/suitecloud-sdk-core
          '';

          nativeBuildInputs = [
            pkgs.nodejs_24
            pkgs.openjdk
            pkgs.jq
          ];

          dontNpmBuild = true;

          meta = with lib; {
            description = "Command-line interface for developing on the SuiteCloud platform";
            homepage = "https://www.npmjs.com/package/@oracle/suitecloud-cli";
            license = licenses.unfree;
            maintainers = [ ];
            platforms = platforms.linux ++ platforms.darwin;
          };
        };

        # Fetch the SuiteCloud CLI JAR file
        sdfFileName = "cli-2026.2.0.jar";
        basePath = "https://system.netsuite.com/download/suitecloud-sdk/26.2";

        suiteCloudCliJar = pkgs.fetchurl {
          url = "${basePath}/${sdfFileName}";
          sha256 = "sha256-X/Y2PP/S9mx2l0QlUhoK0bXLSfD6W/12bQm+46CZS8A=";
        };

      in
      {
        # Default package is the CLI wrapper
        packages = {
          suitecloud-cli = suitecloud-cli;
          default = self.packages.${system}.suitecloud-cli;
        };

        # Home Manager module for a complete installation
        homeManagerModules.default = {
          # Install the suitecloud-cli NPM wrapper
          home.packages = [ self.packages.${system}.suitecloud-cli ];

          # The CLI wrapper expects the JAR file to be in this specific location.
          # This module links the fetched JAR to the correct path in the user's home directory.
          home.file.".suitecloud-sdk/cli/${sdfFileName}" = {
            source = suiteCloudCliJar;
          };
        };

        devShells.default = pkgs.mkShell {
          name = "suitecloud-shell";
          packages = [ self.packages.${system}.suitecloud-cli ];
          shellHook = ''
            # Create the required directory and symlink the JAR for this dev shell session
            if [ ! -f "$HOME/.suitecloud-sdk/cli/${sdfFileName}" ]; then
              echo "Setting up SuiteCloud CLI JAR for this shell session... ⚙️"
              mkdir -p "$HOME/.suitecloud-sdk/cli"
              ln -sf "${suiteCloudCliJar}" "$HOME/.suitecloud-sdk/cli/${sdfFileName}"
            fi
            echo "SuiteCloud CLI is ready to use. ✅"
          '';
        };
      }
    );
}
