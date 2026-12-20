{ config, lib, pkgs, vars, ... }:
let
  # Official Google Chrome in Docker with a web-based remote desktop
  # (Kasm Workspaces image, KasmVNC): open https://dabass:6901 in any browser
  # on the LAN (or over WireGuard) and log in as `kasm_user`. No VNC client
  # needed; audio is streamed too.
  #
  # Official Chrome rather than Chromium because it ships the Widevine DRM
  # module, which YouTube TV, Netflix and similar services require.
  image = "kasmweb/chrome:1.19.0";

  # Chrome profile (logins, cookies, extensions, settings) persists here so
  # you stay signed in across container restarts and image upgrades. Only the
  # profile is mounted, not the whole home directory, so the image's desktop
  # defaults keep working.
  dataDir = "${vars.serviceConfigRoot}/chrome";

  # The Kasm image always runs as kasm-user, uid/gid 1000.
  kasmUid = "1000";

  # HTTPS with a self-signed cert (accept the browser warning once). KasmVNC
  # serves only HTTPS, which is also what the client needs for clipboard and
  # audio.
  port = 6901;

  # Web desktop password. Create it with agenix (docker --env-file format):
  #   cd secrets && agenix -e chromeEnv.age -i /persist/nixos-keys/id_ed25519
  #     VNC_PW=<something long>
  # then `git add secrets/chromeEnv.age` (flakes only see tracked files) and
  # rebuild. Until it exists, the module falls back to the password below,
  # which is in the Nix store and this repo: change it before relying on it.
  envSecret = ../../secrets/chromeEnv.age;
  hasEnvSecret = builtins.pathExists envSecret;
in
{
  virtualisation.docker.enable = true;
  virtualisation.oci-containers.backend = "docker";

  age.secrets = lib.mkIf hasEnvSecret {
    chromeEnv.file = envSecret;
  };

  systemd.services.chrome-seed = {
    description = "Prepare Chrome profile directory";
    before = [ "docker-chrome.service" ];
    requiredBy = [ "docker-chrome.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      install -d -m 0700 -o ${kasmUid} -g ${kasmUid} ${dataDir}
    '';
  };

  virtualisation.oci-containers.containers.chrome = {
    inherit image;
    environment = lib.optionalAttrs (!hasEnvSecret) {
      VNC_PW = "changeme";
    };
    environmentFiles = lib.optional hasEnvSecret config.age.secrets.chromeEnv.path;
    volumes = [ "${dataDir}:/home/kasm-user/.config/google-chrome" ];
    ports = [ "${toString port}:6901" ];
    extraOptions = [
      # Fixed hostname: Chrome's profile lock records it, and a new random
      # hostname after recreation makes Chrome think the profile is in use.
      "--hostname=chrome"
      # Chrome crashes tabs with Docker's default 64 MB /dev/shm.
      "--shm-size=1g"
      "--memory=4g"
      "--cpus=3"
    ];
  };

  # Docker publishes ports through its own iptables chains, ahead of the NixOS
  # firewall, so networking.firewall.allowedTCPPorts doesn't control them.
  # Filter the published port in DOCKER-USER instead (conntrack matches the
  # port the client originally connected to, before Docker's DNAT):
  #  - private source addresses only: the LAN plus WireGuard clients, whose
  #    tunnel addresses are private ranges too (same list as traefik's
  #    local-ip-whitelist);
  #  - nothing arriving over wg0, the Mullvad tunnel, whose 10.x addresses
  #    would otherwise pass the private-range check.
  networking.firewall.extraCommands = ''
    iptables -N CHROME-WEB 2>/dev/null || iptables -F CHROME-WEB
    iptables -A CHROME-WEB -i wg0 -j DROP
    iptables -A CHROME-WEB -s 10.0.0.0/8 -j RETURN
    iptables -A CHROME-WEB -s 172.16.0.0/12 -j RETURN
    iptables -A CHROME-WEB -s 192.168.0.0/16 -j RETURN
    iptables -A CHROME-WEB -j DROP
    iptables -N DOCKER-USER 2>/dev/null || true
    iptables -D DOCKER-USER -p tcp -m conntrack --ctorigdstport ${toString port} -j CHROME-WEB 2>/dev/null || true
    iptables -I DOCKER-USER -p tcp -m conntrack --ctorigdstport ${toString port} -j CHROME-WEB
  '';
  networking.firewall.extraStopCommands = ''
    iptables -D DOCKER-USER -p tcp -m conntrack --ctorigdstport ${toString port} -j CHROME-WEB 2>/dev/null || true
    iptables -F CHROME-WEB 2>/dev/null || true
    iptables -X CHROME-WEB 2>/dev/null || true
  '';
}
