{pkgs, ...}: {
  imports = [./tart-host.nix ./tlamini-host.nix];

  # Give Tart's VirtioFS shares headroom in the host-wide file and vnode tables
  # while keeping kern.maxfilesperproc well below kern.maxfiles so one VM purges
  # before starving the host.
  launchd.daemons.set-maxfiles.serviceConfig = {
    ProgramArguments = [
      "/usr/sbin/sysctl"
      "-w"
      "kern.maxfiles=524288"
      "kern.maxfilesperproc=131072"
      "kern.maxvnodes=524288"
    ];
    RunAtLoad = true;
  };

  # We install Nix using a separate installer so we don't want nix-darwin
  # to manage it for us. This tells nix-darwin to just use whatever is running.
  # nix.useDaemon = true;
  nix.enable = false;

  # use flakes
  nix.channel.enable = false;

  # Keep in async with vm-shared.nix. (todo: pull this out into a file)
  nix = {
    # We need to enable flakes
    extraOptions = ''
      experimental-features = nix-command flakes
      keep-outputs = true
      keep-derivations = true
    '';
  };

  # Disable IPv6 on all active macOS network services during activation.
  system.activationScripts.postActivation.text = ''
    /usr/sbin/networksetup -listallnetworkservices | while IFS= read -r svc; do
      case "$svc" in
        ""|"An asterisk "*|\**) continue ;;
      esac
      if ! /usr/sbin/networksetup -setv6off "$svc" 2>/dev/null; then
        echo "warning: could not disable IPv6 on network service: $svc" >&2
      fi
    done
  '';

  nixpkgs.config.allowUnfree = true;
}
