{ pkgs, inputs, ... }:

{
  environment.systemPackages = with pkgs; [
    git
    curl
    wget
    vim
    htop
    ripgrep
    jq
    tree
    inputs.herdr-nix.packages.${pkgs.stdenv.hostPlatform.system}.herdr

    # Codex is provided by ai-vpn.nix as a VPN-only wrapper.
  ];
}
