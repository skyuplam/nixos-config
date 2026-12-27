{
  config,
  lib,
  ...
}: let
  settings = config.sandboxvm.network;
  vms = lib.attrValues config.sandboxvm.vms;

  # Per bridge port: only the VM's own MAC and IPv4 address, and only IPv4
  # and ARP. Bridged (layer 2) frames never traverse the inet tables below,
  # so this is what stops a guest from spoofing the host or another guest.
  antiSpoofRules =
    lib.concatMap (vm: let
      mac = lib.toLower vm.mac;
      port = "iifname \"${vm.tap}\"";
    in [
      "${port} ether saddr != ${mac} counter drop comment \"${vm.id}: spoofed MAC\""
      "${port} ether type != { ip, arp } counter drop comment \"${vm.id}: non-IPv4 frame\""
      "${port} ether type ip ip saddr != ${vm.guestAddress} counter drop comment \"${vm.id}: spoofed IPv4 source\""
      "${port} ether type arp arp saddr ether != ${mac} counter drop comment \"${vm.id}: spoofed ARP sender MAC\""
      "${port} ether type arp arp saddr ip != ${vm.guestAddress} counter drop comment \"${vm.id}: spoofed ARP sender IP\""
    ])
    vms;

  # Fleet workers are reached only by host-initiated SSH (a local-delivery
  # path, not forwarded) and need no Internet. Drop everything forwarded from
  # or to them. Empty when no Fleet VM exists, leaving the ruleset for other
  # guests unchanged.
  fleetVms = lib.filter (vm: vm.os == "fleet-nixos" || vm.os == "fleet-windows") vms;
  # Each rule is preceded by a blank line and indented to match the (already
  # dedented) chain body it is interpolated into.
  fleetForwardDropRules =
    lib.concatMapStrings (vm:
      "\n\n  iifname \"${settings.bridge}\" ip saddr ${vm.guestAddress} counter drop comment \"Block all forwarded egress from fleet guest ${vm.id}\""
      + "\n\n  oifname \"${settings.bridge}\" ip daddr ${vm.guestAddress} counter drop comment \"Block all forwarded ingress to fleet guest ${vm.id}\"")
    fleetVms;
in {
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

  systemd.network = {
    netdevs."20-${settings.bridge}".netdevConfig = {
      Kind = "bridge";
      Name = settings.bridge;
    };

    networks =
      {
        "20-${settings.bridge}" = {
          matchConfig.Name = settings.bridge;

          address = [
            "${settings.hostAddress}/${toString settings.prefixLength}"
          ];

          routingPolicyRules = [
            {
              From = settings.subnet;
              Table = 254;
              Priority = 8;
            }
          ];

          networkConfig = {
            ConfigureWithoutCarrier = true;
            IPv4Forwarding = true;
            IPv6AcceptRA = false;
            LinkLocalAddressing = "no";
          };

          linkConfig.RequiredForOnline = "no";
        };
      }
      // lib.listToAttrs (map (vm:
          lib.nameValuePair "21-${vm.tap}" {
            matchConfig.Name = vm.tap;

            networkConfig = {
              Bridge = settings.bridge;
              IPv6AcceptRA = false;
              LinkLocalAddressing = "no";
            };

            # Isolated ports cannot forward to each other, only to the
            # (non-isolated) bridge device itself, so guests have no layer 2
            # path between them. The inet forward chain only sees routed
            # traffic and cannot enforce this.
            bridgeConfig.Isolated = true;

            linkConfig.RequiredForOnline = "no";
          })
        vms);
  };

  networking = {
    hosts = lib.mapAttrs' (name: vm: lib.nameValuePair vm.guestAddress [name]) config.sandboxvm.vms;

    nftables.enable = true;

    firewall = {
      enable = true;
      backend = "nftables";
      filterForward = true;

      # Preserve the host's existing WireGuard-compatible behavior.
      checkReversePath = "loose";

      # Do not put pi-br0 here. A trusted interface would give the guest
      # broad access to services on the host.
      trustedInterfaces = lib.mkAfter [
        "virbr0"
      ];

      # The earlier pi-agent-isolation table blocks forbidden destinations.
      # Traffic is accepted here only if policy routing chose wg0.
      extraForwardRules = ''
        iifname "${settings.bridge}" \
          oifname "${settings.egressInterface}" \
          ip saddr ${settings.subnet} \
          counter accept \
          comment "Pi MicroVM to public Internet through designated uplink"
      '';
    };

    nftables.tables = {
      "sandboxvm-antispoof" = {
        family = "bridge";
        content =
          ''
            chain prerouting {
              type filter hook prerouting priority -200; policy accept;

          ''
          + lib.concatMapStrings (rule: "    ${rule}\n") antiSpoofRules
          + ''
            }
          '';
      };

      # This table runs before the normal NixOS firewall input/forward chains.
      # Drop verdicts are final across later base chains.
      "pi-agent-isolation" = {
        family = "inet";
        content = ''
          set blocked_ipv4 {
            type ipv4_addr
            flags interval
            elements = {
              0.0.0.0/8,
              10.0.0.0/8,
              100.64.0.0/10,
              127.0.0.0/8,
              169.254.0.0/16,
              172.16.0.0/12,
              192.0.0.0/24,
              192.0.2.0/24,
              192.168.0.0/16,
              198.18.0.0/15,
              198.51.100.0/24,
              203.0.113.0/24,
              224.0.0.0/4,
              240.0.0.0/4
            }
          }

          chain input {
            type filter hook input priority -10; policy accept;

            # Permit replies to connections initiated by the host, notably
            # SSH from 192.168.83.1 to the guest.
            iifname "${settings.bridge}" \
              ct state { established, related } \
              accept

            # Reject all new guest-initiated connections to the host.
            iifname "${settings.bridge}" \
              counter drop \
              comment "Block Pi MicroVM access to host services"
          }

          chain forward {
            type filter hook forward priority -10; policy accept;

            iifname "${settings.bridge}" \
              meta nfproto ipv6 \
              counter drop \
              comment "Block IPv6 from Pi bridge"${fleetForwardDropRules}

            iifname "${settings.bridge}" \
              ip saddr != ${settings.subnet} \
              counter drop \
              comment "Reject spoofed source from Pi bridge"

            iifname "${settings.bridge}" \
              ip daddr @blocked_ipv4 \
              counter drop \
              comment "Block Pi MicroVM access to private and reserved IPv4"

            iifname "${settings.bridge}" \
              oifname "${settings.bridge}" \
              counter drop \
              comment "Prevent Pi bridge lateral traffic"
          }
        '';
      };

      "pi-agent-nat" = {
        family = "ip";
        content = ''
          chain postrouting {
            type nat hook postrouting priority srcnat; policy accept;

            iifname "${settings.bridge}" \
              oifname "${settings.egressInterface}" \
              ip saddr ${settings.subnet} \
              masquerade \
              comment "NAT Pi MicroVM through designated uplink"
          }
        '';
      };
    };
  };
}
