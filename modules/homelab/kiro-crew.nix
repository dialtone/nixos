{ config, lib, pkgs, vars, ... }:
let
  # Repos the agents can work on, mounted at /home/kirocrew/code.
  # Agent commands can reach anything mounted into the container, so only put
  # code here that you're fine with the agents touching.
  workspaceDir = "${vars.mainArray}/KiroCrew"; # Samba share, see samba.nix

  # Everything Kiro Crew keeps between runs (its home dir: ~/.kiro/crew state,
  # sessions, memory, skills, schedules, kiro-cli credentials) lives here on the
  # host, so it survives container recreation, image upgrades and rebuilds.
  dataDir = "${vars.serviceConfigRoot}/kirocrew";

  image = "ghcr.io/kirodotdev/kirocrew:stable";

  # Kiro Crew runs as the samba `share` user (like hermes.nix) so files in the
  # workspace are editable from both sides; the mergerfs array is mounted as
  # that user anyway.
  uid = toString config.users.users.share.uid;
  gid = toString config.users.groups.share.gid;
  docker = "${config.virtualisation.docker.package}/bin/docker";
in
{
  virtualisation.docker.enable = true;
  virtualisation.oci-containers.backend = "docker";

  # A bind mount starts empty (unlike a named volume, which Docker fills from the
  # image), so seed ${dataDir} once before the first start:
  #  - from the old `kirocrew-home` named volume if it exists (migration, keeps
  #    the running crew's data), otherwise
  #  - from the image's own /home/kirocrew.
  # Seeding runs only while the dir is missing; it is never re-seeded. The
  # old volume is left in place as a backup (docker volume rm kirocrew-home).
  #
  # Before every start it also makes sure the workspace and the data dir belong
  # to the `share` user. For the workspace this matters on the real disks: the
  # mergerfs mount *displays* everything as share:share (uid=/gid= options), but
  # writes are checked against the owner on the underlying branches, and chown
  # through mergerfs is what changes those.
  systemd.services.kirocrew-seed = {
    description = "Prepare Kiro Crew data and workspace directories";
    after = [ "docker.service" ];
    requires = [ "docker.service" ];
    before = [ "docker-kirocrew.service" ];
    requiredBy = [ "docker-kirocrew.service" ];
    path = [ pkgs.gnutar pkgs.coreutils ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      install -d -m 0775 ${workspaceDir}
      chown ${uid}:${gid} ${workspaceDir}

      if [ -e ${dataDir} ]; then
        # Re-own once if it was seeded or created as another user.
        [ "$(stat -c %u:%g ${dataDir})" = "${uid}:${gid}" ] || chown -R ${uid}:${gid} ${dataDir}
        exit 0
      fi
      install -d -m 0755 ${vars.serviceConfigRoot}
      tmp=${dataDir}.seeding
      rm -rf "$tmp"
      mkdir -p "$tmp"
      if ${docker} volume inspect kirocrew-home >/dev/null 2>&1; then
        echo "seeding ${dataDir} from the kirocrew-home volume"
        ${docker} run --rm --entrypoint tar -v kirocrew-home:/from:ro ${image} \
          -C /from -cf - . | tar -C "$tmp" --numeric-owner -xpf -
      else
        echo "seeding ${dataDir} from ${image}"
        ${docker} run --rm --entrypoint tar ${image} \
          -C /home/kirocrew -cf - . | tar -C "$tmp" --numeric-owner -xpf -
      fi
      mv "$tmp" ${dataDir}
      chown -R ${uid}:${gid} ${dataDir}
    '';
  };

  # Kiro Crew gateway. The Kiro Crew desktop app on the Mac connects to it through
  # an SSH tunnel:  ssh -fN -L 5476:localhost:5476 <user>@<host>
  # Kept on loopback on purpose (not routed through traefik): upstream says not to
  # expose the gateway on the LAN.
  #
  # First run, on the host (or just run scripts/setup-kirocrew.sh):
  #   docker exec -it kirocrew kiro-cli login   # creds persist in dataDir
  #   docker exec -it kirocrew kirocrew doctor
  #   docker exec -it kirocrew kirocrew token   # sign-in link for the dashboard/app
  virtualisation.oci-containers.containers.kirocrew = {
    inherit image;
    user = "${uid}:${gid}";
    environment.HOME = "/home/kirocrew";
    volumes = [
      "${dataDir}:/home/kirocrew" # all Crew state + kiro-cli credentials
      "${workspaceDir}:/home/kirocrew/code"
    ];
    ports = [ "127.0.0.1:5476:5476" ];
    # Kiro Crew runs agent commands in a user-namespace sandbox (unshare +
    # mount). Docker's default seccomp profile blocks that, so use upstream's
    # profile: Docker's default plus unconditional unshare/clone/mount/umount2.
    # Copied from kirodotdev/KiroCrew docker/seccomp/kirocrew-seccomp.json.
    # (Much narrower than seccomp=unconfined or --privileged.) NixOS has no
    # AppArmor enabled here, so apparmor=unconfined isn't needed.
    extraOptions = [
      "--security-opt=seccomp=${./kiro-crew/seccomp.json}"
      # Kiro Crew can't put each agent in its own cgroup inside Docker (no
      # systemd-run), so its per-agent fork-bomb / memory ceilings are off and it
      # logs a SECURITY warning. Upstream's advice is an external container
      # limit instead; these cap the whole crew. Values are a judgment call:
      # upstream suggests a 10 GB+ host for Crew. Keep --memory above
      # agent.resource_critical_gb (2 GB default) or Crew reports "critical".
      "--memory=12g"
      "--memory-swap=12g"
      "--cpus=4"
      "--pids-limit=4096"
    ];
    # Optional: instead of interactive `kiro-cli login`, put KIRO_API_KEY=... in an
    # agenix secret and uncomment (also add it to secrets/default.nix + secrets.nix).
    # environmentFiles = [ config.age.secrets.kiroCrewEnv.path ];
  };
}
