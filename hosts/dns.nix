{ lib, modulesPath, pkgs, ... }:

let
  zone = "home.arpa";
  zoneFile = ../zones/db.home.arpa;
  cacheClients = [ "127.0.0.1/32" "::1/128" "192.168.0.0/24" ];
  upstreams = [ "1.1.1.1" "1.0.0.1" ];

  checkedZone = pkgs.runCommand "dns-zone-${zone}" { nativeBuildInputs = [ pkgs.bind ]; } ''
    named-checkzone ${lib.escapeShellArg zone} ${zoneFile}
    cp ${zoneFile} "$out"
  '';
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ../modules/deploy.nix
  ];

  system.stateVersion = "26.05";
  proxmoxLXC.manageHostName = true;
  networking.hostName = "dns";

  # The LXC host manages network addresses and firewall policy.
  networking.firewall.enable = false;
  networking.nameservers = upstreams;
  services.resolved.enable = false;
  users.users.root.initialHashedPassword = "!";
  users.users.root.openssh.authorizedKeys.keyFiles = [ ../keys/nekorobi-0.pub ];

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    # Nested build namespaces are unavailable with some LXC host policies.
    sandbox = lib.mkDefault false;
  };

  environment.systemPackages = [ pkgs.git pkgs.dig ];

  services.coredns = {
    enable = true;
    config = ''
      ${zone}:53 {
          errors
          file ${checkedZone} ${zone} {
              reload 0
          }
      }

      .:53 {
          errors
          health 127.0.0.1:8080
          acl {
              allow net ${lib.concatStringsSep " " cacheClients}
              block
          }
          cache 300
          forward . ${lib.concatStringsSep " " upstreams} {
              max_concurrent 256
          }
          loop
      }
    '';
  };

  environment.etc."coredns/authoritative-zone".text = "${zone}.\n";
}
