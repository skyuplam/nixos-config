{
  pkgs,
  ...
}: {
  home = {
    packages = with pkgs; [
      alejandra
      statix
      nil
    ];
  };
}
