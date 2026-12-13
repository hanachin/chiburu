{
  description = "Chiburu compiler and Cloudflare Workers development tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
    in
    {
      devShells = nixpkgs.lib.genAttrs systems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          rubyWith = extraGems: pkgs.ruby_4_0.withPackages (gems:
            [ gems.base64 gems.rake gems.rbs ] ++ (extraGems gems)
          );
          validationRuby = rubyWith (gems: [ gems.minitest ]);
          isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
          # The pinned mruby package is marked broken on Darwin because of its tests.
          mruby = if isDarwin then pkgs.mruby.overrideAttrs (old: {
            doCheck = false;
            meta = old.meta // { broken = false; };
          }) else pkgs.mruby;
          java = if isDarwin then pkgs.zulu21 else pkgs.jdk21_headless;
          mrubyReference = mruby.overrideAttrs (_: {
            pname = "chiburu-mruby-reference";
            MRUBY_CONFIG = ./validation/mruby_reference.rb;
          });
          cfScript = ''
            set -e
            if [ ! -r "$SSL_CERT_FILE" ]; then
              export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
            fi
            cli="$PWD/node_modules/cf/bin/cf"
            if [ ! -f "$cli" ]; then
              printf '%s\n' 'Run cf from the Worker example after pnpm install --frozen-lockfile.' >&2
              exit 1
            fi
            exec ${pkgs.nodejs_24}/bin/node "$cli" "$@"
          '';
          cf = if isDarwin then pkgs.writeShellScriptBin "cf" cfScript else pkgs.buildFHSEnv {
            name = "cf";
            targetPkgs = p: [ p.cacert ];
            runScript = pkgs.writeShellScript "chiburu-cf" cfScript;
          };
          shell = ruby: extraPackages: pkgs.mkShell {
            packages = [
              ruby
              pkgs.cargo
              pkgs.rustc
              mruby
              pkgs.wabt
              pkgs.binaryen
              pkgs.nodejs_24
              pkgs.corepack_24
              cf
            ] ++ extraPackages;

            RUBY_BOX = "1";
            RUBY = "${ruby}/bin/ruby";
            MRBC = "${mruby}/bin/mrbc";
            MRUBY = "${mruby}/bin/mruby";
            WAT2WASM = "${pkgs.wabt}/bin/wat2wasm";
            NODE = "${pkgs.nodejs_24}/bin/node";
          };
          validationShell = extraPackages: (shell validationRuby ([ mrubyReference java pkgs.curl ] ++ extraPackages)).overrideAttrs (_: {
            MRUBY_REFERENCE = "${mrubyReference}/bin/mruby";
            JAVA = "${java}/bin/java";
          });
        in
        {
          default = shell (rubyWith (_: [ ])) [ ];
          validation = validationShell [ ];
        }
      );
    };
}
