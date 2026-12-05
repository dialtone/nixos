#!/usr/bin/env bash
# One-time setup for the Kiro Crew gateway on dabass.
#
# Run on dabass as root, from this repo, after pulling the commit that adds
# modules/homelab/kiro-crew.nix (and disables hermes.nix):
#
#   ./scripts/setup-kirocrew.sh
#
# It rebuilds NixOS, waits for the kirocrew container, signs kiro-cli in
# (credentials persist in /persist/opt/services/kirocrew on the host), checks that the agents can
# write to the workspace, runs `kirocrew doctor` and prints a sign-in link.
# Safe to re-run: steps that are already done are skipped.
set -euo pipefail

REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"

MODULE=modules/homelab/kiro-crew.nix
CONTAINER=kirocrew
UNIT=docker-$CONTAINER.service
PORT=5476
WORKSPACE=/mnt/storage/KiroCrew # keep in sync with workspaceDir in $MODULE

die() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
in_crew() { docker exec "$CONTAINER" "$@"; }

[[ $(hostname) == dabass ]] || die "run this on dabass"
[[ $EUID -eq 0 ]] || die "run this as root"
for cmd in nixos-rebuild git curl; do
  command -v "$cmd" >/dev/null || die "missing $cmd"
done
[[ -f $MODULE ]] || die "$MODULE not found; pull the latest config first"

# Flakes only see files tracked by git.
if ! git ls-files --error-unmatch "$MODULE" >/dev/null 2>&1; then
  step "Tracking $MODULE in git"
  git add "$MODULE"
fi

step "Rebuilding NixOS"
nixos-rebuild switch --flake ".#dabass"

step "Waiting for the container"
for _ in $(seq 1 60); do
  systemctl is-active --quiet "$UNIT" && in_crew true 2>/dev/null && break
  sleep 2
done
systemctl is-active --quiet "$UNIT" || {
  systemctl status --no-pager "$UNIT" | head -n 10 || true
  docker logs --tail 30 "$CONTAINER" 2>&1 || true
  die "$UNIT did not come up (first start pulls the image, re-run if it was slow)"
}

step "Checking the gateway answers on 127.0.0.1:$PORT"
for _ in $(seq 1 30); do
  curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "http://127.0.0.1:$PORT/api/health" || {
  docker logs --tail 30 "$CONTAINER" 2>&1 || true
  die "gateway health check failed"
}
echo

step "Signing in kiro-cli (default agent)"
if in_crew kiro-cli whoami >/dev/null 2>&1; then
  echo "already signed in:"
  in_crew kiro-cli whoami || true
else
  echo "Follow the device-code prompt below (open the URL on any device)."
  docker exec -it "$CONTAINER" kiro-cli login
fi

step "Checking the agents can write to $WORKSPACE"
if in_crew sh -c 'f=$HOME/code/.kirocrew-write-test && touch "$f" && rm -f "$f"'; then
  echo "ok"
else
  CUID=$(in_crew id -u) CGID=$(in_crew id -g)
  cat <<EOF
warning: the container user (uid $CUID, gid $CGID) can't write to $WORKSPACE.
Fix it in $MODULE by changing the tmpfiles rule owner, e.g.
  systemd.tmpfiles.rules = [ "d \${workspaceDir} 0775 $CUID $CGID - -" ];
then rebuild. (A plain chown would be reset by tmpfiles on the next boot.)
EOF
fi

step "kirocrew doctor"
in_crew kirocrew doctor || echo "warning: doctor reported problems, see above"

step "Dashboard sign-in link (open within 5 minutes, through the tunnel)"
in_crew kirocrew token || echo "warning: could not create a token; run: docker exec -it $CONTAINER kirocrew token"

cat <<EOF

Done. Next steps:

  1. Commit the config:  git commit -m "replace hermes with kiro crew" $MODULE \\
       modules/homelab/default.nix modules/homelab/traefik.nix secrets/default.nix \\
       scripts/setup-kirocrew.sh
  2. On the Mac, in the Kiro Crew app: Settings -> Developer -> Gateway, turn off
     "Run a local gateway", then quit the app.
  3. Open the tunnel from the Mac (or tick "Keep an SSH tunnel to this crew open"
     in the app's Add/Edit Remote Crew):
       ssh -fN -L $PORT:localhost:$PORT dialtone@dabass
       curl -s http://localhost:$PORT/api/health   # expect {"ok": true, ...}
  4. Reopen the app. If it asks to sign in, open the link printed above, or get
     a fresh one:  ssh dialtone@dabass sudo docker exec $CONTAINER kirocrew token
  5. Put repos for the agents in $WORKSPACE (~/code inside the container).

Crew state (sessions, memory, skills, schedules, kiro-cli login) lives on the host
in /persist/opt/services/kirocrew, so upgrades and rebuilds resume where they
left off. If you ran Kiro Crew before with the kirocrew-home volume, it was
copied there on this rebuild; once everything looks right you can drop it:
  docker volume rm kirocrew-home

Useful later:
  docker logs -f $CONTAINER
  systemctl restart $UNIT
  docker exec -it $CONTAINER kirocrew doctor
  Upgrade: docker pull ghcr.io/kirodotdev/kirocrew:stable && systemctl restart $UNIT
EOF
