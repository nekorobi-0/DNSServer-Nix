{ config, lib, pkgs, ... }:

let
  deployUser = "dns-deploy";
  queue = "/var/lib/dns-deploy-hook";
  tokenFile = "/etc/dns-deploy/token";
  repository = "https://github.com/nekorobi-0/DNSServer-Nix.git";
  nix = lib.getExe' config.nix.package "nix";
  nixEnv = lib.getExe' config.nix.package "nix-env";
  tailscale = lib.getExe config.services.tailscale.package;
  deployCommand = pkgs.writeShellScript "request-dns-deploy" ''
    exec ${lib.getExe' pkgs.systemd "systemctl"} --no-ask-password start dns-deploy.service
  '';
in
{
  users.groups.${deployUser} = { };
  users.users.${deployUser} = {
    isSystemUser = true;
    group = deployUser;
    shell = pkgs.bash;
  };

  services.openssh = {
    enable = true;
    startWhenNeeded = false;
    openFirewall = false;
    allowSFTP = false;
    authorizedKeysInHomedir = false;
    settings = {
      AllowUsers = [ "root" deployUser ];
      AuthenticationMethods = "publickey";
      DisableForwarding = true;
      PermitUserRC = false;
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
    extraConfig = ''
      Match User ${deployUser}
        ForceCommand ${deployCommand}
        PermitTTY no
    '';
  };

  security.polkit = {
    enable = true;
    extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (subject.user === "${deployUser}" &&
            action.id === "org.freedesktop.systemd1.manage-units" &&
            action.lookup("unit") === "dns-deploy.service" &&
            action.lookup("verb") === "start") {
          return polkit.Result.YES;
        }
      });
    '';
  };

  services.tailscale = {
    enable = true;
    interfaceName = "userspace-networking";
  };

  systemd.services.dns-deploy-serve = {
    description = "Serve the DNS deployment receiver on the tailnet";
    wantedBy = [ "multi-user.target" ];
    requires = [ "tailscaled.service" "dns-deploy-hook.service" ];
    after = [ "tailscaled.service" "dns-deploy-hook.service" ];
    partOf = [ "tailscaled.service" ];
    unitConfig = {
      ConditionPathExists = tokenFile;
      StartLimitIntervalSec = 0;
    };
    preStart = ''
      ${tailscale} status --json --peers=false | ${lib.getExe pkgs.jq} -e '.BackendState == "Running"' >/dev/null
      ${tailscale} set --hostname=dns-deploy --accept-dns=false
    '';
    serviceConfig = {
      ExecStart = "${tailscale} serve --yes --https=443 http://127.0.0.1:8787";
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };

  systemd.services.dns-deploy-hook = {
    description = "Accept deployment requests from Tailscale Serve";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = tokenFile;
    serviceConfig = {
      DynamicUser = true;
      StateDirectory = "dns-deploy-hook";
      StateDirectoryMode = "0700";
      LoadCredential = "token:${tokenFile}";
      ExecStart = "${lib.getExe pkgs.python3} ${./deploy-hook.py}";
      Restart = "on-failure";
    };
  };

  systemd.paths.dns-deploy = {
    description = "Watch for a verified DNS deployment request";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathExists = "${queue}/pending";
  };

  systemd.services.dns-deploy = {
    description = "Build, activate and verify the DNS container system generation";
    restartIfChanged = false;
    stopIfChanged = false;
    path = [ pkgs.coreutils pkgs.curl pkgs.dig pkgs.git pkgs.gnugrep ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "dns-deploy";
      StateDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/dns-deploy";
      TimeoutStartSec = "55min";
    };
    script = ''
      requestedCommit=""
      if test -f ${queue}/pending; then
        mv -T -- ${queue}/pending "$STATE_DIRECTORY/request"
        read -r requestedCommit < "$STATE_DIRECTORY/request"
        if [[ ! "$requestedCommit" =~ ^[0-9a-f]{40}$ ]]; then
          echo "Invalid commit SHA in deployment request" >&2
          exit 1
        fi
      fi

      git init --quiet repository
      cd repository
      timeout 2m git fetch --no-tags --depth=1 ${lib.escapeShellArg repository} refs/heads/main
      head=$(git rev-parse FETCH_HEAD)
      if test -n "$requestedCommit" && test "$requestedCommit" != "$head"; then
        printf 'Skipping %s because main is now %s\n' "$requestedCommit" "$head"
        exit 0
      fi
      git checkout --detach --force "$head"
      git log -1 --oneline

      timeout 40m ${nix} build --no-update-lock-file --out-link "$STATE_DIRECTORY/candidate" \
        .#nixosConfigurations.dns.config.system.build.toplevel

      profile=/nix/var/nix/profiles/system
      candidate=$(readlink -e "$STATE_DIRECTORY/candidate")
      previous=$(readlink -e "$profile")

      check_authority() {
        local response
        response=$(dig @127.0.0.1 "$(cat /etc/coredns/authoritative-zone)" SOA "$1" \
          +norecurse +time=2 +tries=1 +noall +comments +answer) &&
          grep -Eq 'flags:.*[[:space:]]aa([[:space:];]|$)' <<< "$response" &&
          grep -Eq '^[^;].+[[:space:]]IN[[:space:]]+SOA[[:space:]]' <<< "$response"
      }

      check_dns() {
        curl --fail --silent --show-error --max-time 2 http://127.0.0.1:8080/health >/dev/null &&
          check_authority +notcp && check_authority +tcp
      }

      if test "$candidate" = "$previous" && check_dns; then
        echo "This configuration is already active"
        exit 0
      fi

      ${nixEnv} --profile "$profile" --set "$candidate"
      if "$candidate/bin/switch-to-configuration" switch; then
        for attempt in {1..15}; do
          if check_dns; then
            exit 0
          fi
          sleep 1
        done
      fi

      echo "Activation or CoreDNS check failed. Restoring $previous" >&2
      ${nixEnv} --profile "$profile" --set "$previous"
      "$previous/bin/switch-to-configuration" switch
      exit 1
    '';
  };
}
