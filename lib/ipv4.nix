{lib}: let
  # Every IPv6 literal (RFC 4291) contains at least two colons (including `::`,
  # `::/0`, `[2001:db8::1]:51820`, and `2606:4700:4700::1111#dns.example`).
  # IPv4 literals, CIDRs, `host:port`, and `ip:port#sni` contain at most one.
  isIPv6 = s: builtins.isString s && builtins.match ".*:.*:.*" s != null;

  # Filter IPv6 entries out of a list or comma-separated string of addresses/CIDRs.
  filterIPv4 = value: let
    items =
      if builtins.isList value
      then value
      else if builtins.isString value
      then map lib.strings.trim (lib.splitString "," value)
      else throw "lib/ipv4.nix: filterIPv4 expected a list or string";
  in
    builtins.filter (s: s != "" && !(isIPv6 s)) items;

  # Filter IPv6 keys out of a networking.hosts attribute set.
  filterIPv4Hosts = hosts: lib.filterAttrs (ip: _: !(isIPv6 ip)) hosts;
in {
  inherit isIPv6 filterIPv4 filterIPv4Hosts;
}
