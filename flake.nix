{
  description = "CoreDNS on a NixOS LXC container";

  inputs.nixpkgs.url = "https://channels.nixos.org/nixos-26.05/nixexprs.tar.zst";

  outputs = { nixpkgs, ... }: {
    nixosConfigurations.dns = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [ ./hosts/dns.nix ];
    };
  };
}
