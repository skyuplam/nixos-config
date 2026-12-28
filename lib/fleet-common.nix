# Option types shared by the Fleet service modules.
{lib}: let
  # Absolute path without `..` segments, whitespace, `:` or `%` (systemd
  # specifiers), so it is safe inside LoadCredential= and Environment=.
  absPathType =
    lib.types.addCheck (lib.types.strMatching "(/[A-Za-z0-9._-]+)+")
    (p: !(lib.any (s: s == "." || s == "..") (lib.splitString "/" p)));
in {
  inherit absPathType;

  # A secret in the Nix store is world-readable. The context check also
  # rejects strings built from derivations or store sources.
  credentialPathType = lib.mkOptionType {
    name = "credentialPath";
    description = "absolute path string of a credential file outside the world-readable Nix store, without Nix store context";
    check = p:
      absPathType.check p
      && !(lib.hasPrefix "${builtins.storeDir}/" "${p}/")
      && !(builtins.hasContext p);
    merge = lib.mergeEqualOption;
  };
}
