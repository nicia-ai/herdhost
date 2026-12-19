{ pkgs, inputs, ... }:
let
  unstable = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    overlays = [ inputs.rust-overlay.overlays.default ];
  };
  rust = unstable.rust-bin.stable.latest.minimal.override {
    extensions = [ "clippy" "rustfmt" "rust-src" ];
    targets = [ "wasm32-unknown-unknown" ];
  };
  # Shares compiled crates across git worktrees.
  rustc-cache = pkgs.writeShellScriptBin "agent-rustc-cache" (
    builtins.readFile ./agent-rustc-cache.sh
  );
in
{
  environment.systemPackages = [
    rust
    rustc-cache
  ]
  ++ (with unstable; [
    cargo-nextest
    curl
    duckdb
    fd
    gh
    gnumake
    jq
    nodejs_24
    pkg-config
    pnpm_10
    python3
    ripgrep
    sccache
    sqlite
    stdenv.cc
    tree
    unzip
    uv
    vim
  ]);

  environment.variables = {
    CARGO_BUILD_RUSTC_WRAPPER = "agent-rustc-cache";
    CARGO_INCREMENTAL = "0"; # sccache cannot cache incremental builds
    SCCACHE_CACHE_SIZE = "10G";
  };

  programs.direnv.enable = true;

  programs.tmux = {
    enable = true;
    escapeTime = 0;
  };

  # System-wide, so ~/.gitconfig stays free for `git config --global`.
  programs.git = {
    enable = true;
    lfs.enable = true;
    config.credential = {
      "https://github.com".helper = "!gh auth git-credential";
      "https://gist.github.com".helper = "!gh auth git-credential";
    };
  };
}
