# Workstation side of the tlamini headless Mac Mini agent runner. Shared by
# macbook-pro-m2 (nix-darwin) and tlamws/tlamwb (NixOS).
#
#   * tlamini's SSH host key pinned under the alias "tlamini".
#   * tlamini-deploy: copy a built darwinConfigurations.tlamini system to the
#     Mac Mini and activate it.
#   * tlamini-reset-agent: wipe the agent account's home, processes and
#     persistence on the Mac Mini (runs tlamini-wipe-agent there).
#   * tlamini-ssh: connect to the Mac Mini with that pin.
#   * tlamini-agent: SSH host alias (agent@tlamini, dedicated key, no
#     forwarding) for Git push/fetch and rsync.
#   * tlamini-rex: same as tlamini-agent but lets Rex's -L probe reach sshd.
#
# Settings come from nix-secrets (`tlamini`); everything defaults cleanly so
# this module evaluates before that attribute exists. See machines/tlamini.md.
{
  inputs,
  lib,
  pkgs,
  ...
}: let
  settings = inputs.nix-secrets.tlamini or {};
  hostPublicKey = settings.sshHostPublicKey or null;
  adminUser = "terrencelam";
  defaultHost = settings.host or "tlamini";
  # Interpolated into shell scripts below; allowlist it (hostname or IPv4).
  validDefaultHost =
    lib.assertMsg (builtins.isString defaultHost && builtins.match "[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?" defaultHost != null)
    "tlamini.host must be a plain hostname or IPv4 address";

  # Copy a built darwinConfigurations.tlamini system to the Mac Mini and
  # activate it, like `darwin-rebuild switch` on the machine itself.
  tlaminiDeploy = assert validDefaultHost;
    pkgs.writeShellApplication {
      name = "tlamini-deploy";
      runtimeInputs = [pkgs.openssh];
      text = ''
        if [ $# -lt 1 ] || [ $# -gt 2 ]; then
          echo "usage: tlamini-deploy <darwin-system store path> [host]" >&2
          # shellcheck disable=SC2016 # literal example, not meant to expand
          echo '  e.g. tlamini-deploy "$(nix build --no-link --print-out-paths .#darwinConfigurations.tlamini.system)"' >&2
          exit 2
        fi
        sys=$1
        host=''${2:-${defaultHost}}
        [[ $sys =~ ^/nix/store/[a-z0-9]{32}-darwin-system-[A-Za-z0-9._+-]+$ ]] || { echo "not a darwin-system store path" >&2; exit 2; }
        [ -f "$sys/activate" ] && [ -x "$sys/activate" ] || { echo "$sys/activate missing; build it first" >&2; exit 1; }
        [[ $host =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] || { echo "invalid host" >&2; exit 2; }

        ssh_opts=(
          -o HostKeyAlias=tlamini
          -o StrictHostKeyChecking=yes
          -o UserKnownHostsFile=/dev/null
          -o UpdateHostKeys=no
          -o CheckHostIP=no
          -o ForwardAgent=no
          -o ClearAllForwardings=yes
        )
        identity="$HOME/.ssh/tlamini_${adminUser}_ed25519"
        if [ -f "$identity" ]; then
          # NIX_SSHOPTS is word-split by nix, so the path must not contain whitespace.
          [[ $identity =~ [[:space:]] ]] && { echo "\$HOME must not contain whitespace" >&2; exit 1; }
          ssh_opts+=(-i "$identity" -o IdentitiesOnly=yes)
        fi

        # Requires `extra-trusted-users = ${adminUser}` in tlamini's Nix config.
        # `nix copy` checks signatures by default even for trusted users, and
        # locally built paths are unsigned. The remote daemon honours
        # --no-check-sigs only for trusted users; the transport is SSH with a
        # pinned host key and the paths come from this machine's own store.
        NIX_SSHOPTS="''${ssh_opts[*]}" nix copy --no-check-sigs --to "ssh-ng://${adminUser}@$host" "$sys"
        ssh -t "''${ssh_opts[@]}" -- "${adminUser}@$host" \
          "sudo nix-env -p /nix/var/nix/profiles/system --set $sys && sudo $sys/activate"
      '';
    };

  # Full wipe of the agent account via tlamini-wipe-agent on the Mac Mini.
  tlaminiResetAgent = assert validDefaultHost;
    pkgs.writeShellApplication {
      name = "tlamini-reset-agent";
      runtimeInputs = [pkgs.openssh];
      text = ''
        usage() {
          echo "usage: tlamini-reset-agent [--yes] [host]" >&2
        }
        yes=0
        if [ $# -ge 1 ] && [ "$1" = "--yes" ]; then
          yes=1
          shift
        fi
        if [ $# -gt 1 ] || { [ $# -eq 1 ] && [[ $1 == --* ]]; }; then
          usage
          exit 2
        fi
        host=''${1:-${defaultHost}}
        [[ $host =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] || { echo "invalid host" >&2; exit 2; }

        if [ "$yes" -ne 1 ]; then
          if [ ! -t 0 ]; then
            echo "error: stdin is not a terminal; pass --yes to skip the confirmation" >&2
            exit 2
          fi
          echo "This wipes /Users/agent on $host and kills all agent processes." >&2
          printf "Type 'reset-agent' to continue: " >&2
          answer=""
          IFS= read -r answer || true
          [ "$answer" = "reset-agent" ] || { echo "aborted" >&2; exit 1; }
        fi

        ssh_opts=(
          -o HostKeyAlias=tlamini
          -o StrictHostKeyChecking=yes
          -o UserKnownHostsFile=/dev/null
          -o UpdateHostKeys=no
          -o CheckHostIP=no
          -o ForwardAgent=no
          -o ClearAllForwardings=yes
        )
        identity="$HOME/.ssh/tlamini_${adminUser}_ed25519"
        if [ -f "$identity" ]; then
          ssh_opts+=(-i "$identity" -o IdentitiesOnly=yes)
        fi

        ssh -t "''${ssh_opts[@]}" -- "${adminUser}@$host" \
          "/bin/sh -eu -c 'if [ ! -x /run/current-system/sw/bin/tlamini-wipe-agent ]; then echo \"tlamini-wipe-agent missing; deploy tlamini first with tlamini-deploy\" >&2; exit 1; fi; exec sudo /run/current-system/sw/bin/tlamini-wipe-agent'"
      '';
    };

  tlaminiSsh = assert validDefaultHost;
    pkgs.writeShellApplication {
      name = "tlamini-ssh";
      runtimeInputs = [pkgs.openssh];
      text = ''
        user=agent
        if [ $# -ge 1 ] && [ "$1" != "--" ]; then
          user=$1
          shift
        fi
        [ $# -ge 1 ] && [ "$1" = "--" ] && shift

        host=''${TLAMINI_HOST:-${defaultHost}}
        [[ $host =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] || { echo "invalid host" >&2; exit 2; }
        [[ $user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "invalid user name" >&2; exit 2; }

        opts=()
        # Per-account key (~/.ssh/tlamini_<user>_ed25519), never the agent's key for admin.
        identity="$HOME/.ssh/tlamini_''${user}_ed25519"
        if [ -f "$identity" ]; then
          opts+=(-i "$identity" -o IdentitiesOnly=yes)
        fi
        # Allocate a TTY for interactive sessions (e.g. sudo prompts).
        if [ -t 0 ]; then
          opts+=(-t)
        fi

        # The host key is pinned system-wide as "tlamini". Never fall back to
        # trust-on-first-use.
        exec ssh \
          -o HostKeyAlias=tlamini \
          -o StrictHostKeyChecking=yes \
          -o UserKnownHostsFile=/dev/null \
          -o UpdateHostKeys=no \
          -o CheckHostIP=no \
          -o ForwardAgent=no \
          -o ClearAllForwardings=yes \
          "''${opts[@]}" \
          -- "$user@$host" "$@"
      '';
    };
in {
  environment.systemPackages = [
    tlaminiDeploy
    tlaminiResetAgent
    tlaminiSsh
  ];

  programs.ssh = {
    knownHosts = lib.mkIf (hostPublicKey != null) {
      tlamini = {
        hostNames = ["tlamini"];
        publicKey = hostPublicKey;
      };
    };

    extraConfig = assert validDefaultHost; ''
      Host tlamini-agent
        HostName ${defaultHost}
        User agent
        IdentityFile ~/.ssh/tlamini_agent_ed25519
        IdentitiesOnly yes
        HostKeyAlias tlamini
        StrictHostKeyChecking yes
        UserKnownHostsFile /dev/null
        UpdateHostKeys no
        CheckHostIP no
        ForwardAgent no
        ClearAllForwardings yes

      # Rex probes with `ssh -L`. ClearAllForwardings would strip the -L
      # client side and Rex would hang instead of getting sshd's
      # AllowStreamLocalForwarding refusal and falling back to dial-stdio.
      Host tlamini-rex
        HostName ${defaultHost}
        User agent
        IdentityFile ~/.ssh/tlamini_agent_ed25519
        IdentitiesOnly yes
        HostKeyAlias tlamini
        StrictHostKeyChecking yes
        UserKnownHostsFile /dev/null
        UpdateHostKeys no
        CheckHostIP no
        ForwardAgent no
        ForwardX11 no
        Tunnel no
    '';
  };
}
