{
  description = "Chiburu: Ruby 4.0 / RITE 0400 / Rust no_std WASM development";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-ruby = {
      url = "github:bobvanderlinden/nixpkgs-ruby";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    ruby-nix = {
      url = "github:inscapist/ruby-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    bundix = {
      url = "github:inscapist/bundix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    mruby = { url = "github:mruby/mruby/4.0.0"; flake = false; };
    libm-src = {
      type = "tarball";
      url = "https://static.crates.io/crates/libm/libm-0.2.16.crate";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, nixpkgs-ruby, ruby-nix, bundix, rust-overlay, mruby, libm-src }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      eachSystem = nixpkgs.lib.genAttrs systems;
      environments = eachSystem (system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ rust-overlay.overlays.default nixpkgs-ruby.overlays.default ];
          };
          ruby = pkgs."ruby-4.0.7";
          rubyNix = ruby-nix.lib pkgs;
          gems = (rubyNix {
            name = "chiburu-gems";
            inherit ruby;
            gemset = import ./gemset.nix;
          }).env;
          bundixCli = bundix.packages.${system}.default;
          rust = pkgs.rust-bin.stable."1.98.1".minimal.override {
            targets = [ "wasm32-unknown-unknown" ];
          };
          # nixpkgs' mruby 4.0.0 package contains both mrbc and mruby.
          # It is marked broken on Darwin because its test suite is not
          # supported there. Keep the package and skip that check on Darwin so
          # the existing macOS CLI targets can still obtain mrbc.
          mrubyPackage = if pkgs.stdenv.isDarwin then
            pkgs.mruby.overrideAttrs (old: {
              doCheck = false;
              meta = old.meta // { broken = false; };
            })
          else
            pkgs.mruby;
          mrbc = mrubyPackage;
          reference = mrubyPackage.overrideAttrs (old: {
            pname = "mruby-reference";
            CFLAGS = "-DMRB_UTF8_STRING";
          });
        in { inherit pkgs ruby gems bundixCli rust mrbc reference; });
    in {
      devShells = eachSystem (system:
        let env = environments.${system}; in {
          default = env.pkgs.mkShell {
            packages = [ env.gems env.ruby env.bundixCli env.rust env.mrbc env.reference env.pkgs.binaryen env.pkgs.stdenv.cc env.pkgs.binutils env.pkgs.nodejs_24 env.pkgs.pnpm env.pkgs.git ];
            LIBM_SOURCE = "${libm-src}";
            MRBC = "${env.mrbc}/bin/mrbc";
            MRUBY = "${env.reference}/bin/mruby";
            MRUBY_SOURCE = "${mruby}";
            RUSTC = "${env.rust}/bin/rustc";
            WASM_OPT = "${env.pkgs.binaryen}/bin/wasm-opt";
            NODE = "${env.pkgs.nodejs_24}/bin/node";
          };
        });
      packages = eachSystem (system: {
        mrbc = environments.${system}.mrbc;
        mruby-reference = environments.${system}.reference;
      });
      checks = eachSystem (system:
        let env = environments.${system}; in {
          inherit (env) mrbc;
        });
    };
}
