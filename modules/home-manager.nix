{ home-manager, plasma-manager, pi-radiance-vision, ... }:
{
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit plasma-manager pi-radiance-vision; };
    users.mika.imports = [ ../home ];
  };
}
