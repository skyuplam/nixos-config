{
  isWSL,
  inputs,
  ...
}: {
  config,
  lib,
  pkgs,
  ...
}: {
  imports = [
    (import ./linux-desktop.nix {
      inherit inputs;
      inherit isWSL;
    })
    inputs.rex.homeManagerModules.default
  ];

  # Personal Rex CLI + server; local Unix socket only (no extraListen/allowAnonymous/tailscale)
  programs.rex.enable = true;
  services.rex.enable = true;

  home = {
    packages = with pkgs; [
      samba
    ];
    # This value determines the Home Manager release that your configuration is compatible with. This
    # helps avoid breakage when a new Home Manager release introduces backwards incompatible changes.
    #
    # You can update Home Manager without changing this value. See the Home Manager release notes for
    # a list of state version changes in each release.
    stateVersion = "25.11";
  };
}
