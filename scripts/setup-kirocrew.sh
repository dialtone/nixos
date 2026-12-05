#!/usr/bin/env bash
# Setup (and re-check) for the Kiro Crew gateway on a NixOS host.
#
# Run on the NixOS host as root, from this repo, after pulling the commit that adds
# modules/homelab/kiro-crew.nix (and disables hermes.nix):
#
#   ./scripts/setup-kirocrew.sh              # rebuild + check everything
#   ./scripts/setup-kirocrew.sh --no-rebuild # just re-check the running crew
#
# It rebuilds NixOS, waits for the kirocrew container, signs kiro-cli in with a
# device code (credentials persist in /persist/opt/services/kirocrew on the
# host), checks that the agents can write to the workspace, runs
# `kirocrew doctor` and prints a dashboard sign-in link.
#
# Safe to re-run any time: the rebuild is a no-op when nothing changed, the
# login is skipped when kiro-cli is already signed in (or KIRO_API_KEY is set),
# and nothing here deletes or overwrites Crew data.
set -euo pipefail

REBUILD=1
for arg in "$@"; do
  case $arg in
    --no-rebuild) REBUILD=0 ;;
    -h | --help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (try --help)" >&2; exit 1 ;;
  esac
done

REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"

MODULE=modules/homelab/kiro-crew.nix
CONTAINER=kirocrew
UNIT=docker-$CONTAINER.service
PORT=5476
DATA=/persist/opt/services/kirocrew # keep in sync with dataDir in $MODULE
WORKSPACE=/mnt/storage/KiroCrew     # keep in sync with workspaceDir in $MODULE

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }
step() { printf '\n==> %s\n' "$*"; }
in_crew() { docker exec "$CONTAINER" "$@"; }
healthy() { curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; }
show_logs() {
  systemctl status --no-pager "$UNIT" 2>&1 | head -n 10 || true
  journalctl -u kirocrew-seed --no-pager -n 20 2>&1 || true
  docker logs --tail 30 "$CONTAINER" 2>&1 || true
}

HOST=${FLAKE_HOST:-$(hostname)} # nixosConfigurations.<name> to build; override with FLAKE_HOST=
SSH_TARGET="${SUDO_USER:-$USER}@$(hostname)"
[[ $EUID -eq 0 ]] || die "run this as root (sudo $0)"
for cmd in nixos-rebuild git curl systemctl; do
  command -v "$cmd" >/dev/null || die "missing $cmd"
done
[[ -f $MODULE ]] || die "$MODULE not found; pull the latest config first"

if ((REBUILD)); then
  # Flakes only see files tracked by git.
  for f in "$MODULE" modules/homelab/kiro-crew/seccomp.json; do
    if [[ -f $f ]] && ! git ls-files --error-unmatch "$f" >/dev/null 2>&1; then
      step "Tracking $f in git"
      git add "$f"
    fi
  done
  step "Rebuilding NixOS (no-op if nothing changed)"
  nixos-rebuild switch --flake ".#$HOST"
fi

command -v docker >/dev/null || die "docker not found; did the rebuild run?"

step "Waiting for the container"
# The first start pulls the image, which can take a few minutes.
for _ in $(seq 1 150); do
  systemctl is-active --quiet "$UNIT" && in_crew true 2>/dev/null && break
  systemctl is-failed --quiet "$UNIT" && break
  sleep 2
done
if ! in_crew true 2>/dev/null; then
  show_logs
  die "$UNIT is not running (re-run once the problem above is fixed; nothing is lost)"
fi
echo "running"

step "Checking the gateway answers on 127.0.0.1:$PORT"
for _ in $(seq 1 30); do healthy && break; sleep 2; done
healthy || { show_logs; die "gateway health check failed"; }
curl -fsS "http://127.0.0.1:$PORT/api/health"; echo

step "Signing in kiro-cli (default agent)"
if in_crew kiro-cli whoami >/dev/null 2>&1; then
  echo "already signed in:"
  in_crew kiro-cli whoami || true
elif in_crew sh -c '[ -n "${KIRO_API_KEY:-}" ]'; then
  echo "KIRO_API_KEY is set in the container; skipping interactive login"
elif [[ ! -t 0 || ! -t 1 ]]; then
  warn "not signed in, and no terminal to sign in from; re-run this script interactively"
else
  cat <<'EOF'
Not signed in. kiro-cli will show a URL and a one-time code: open the URL on
your Mac or phone and enter the code. (Work SSO / external IdP accounts can't
use device codes: use KIRO_API_KEY instead, see the comment in kiro-crew.nix.)
EOF
  if docker exec -it "$CONTAINER" kiro-cli login --use-device-flow &&
    in_crew kiro-cli whoami >/dev/null 2>&1; then
    echo "signed in:"
    in_crew kiro-cli whoami || true
  else
    warn "sign-in did not complete; re-run this script to try again"
  fi
fi

step "Checking the agents can write to $WORKSPACE"
write_ok() { in_crew sh -c 'f=/home/kirocrew/code/.kirocrew-write-test && touch "$f" && rm -f "$f"' 2>/dev/null; }
CUID=$(in_crew id -u) CGID=$(in_crew id -g)
if ! write_ok; then
  # On mergerfs the displayed owner can differ from the owner on the real disks;
  # chown through the mount fixes the disks. (kirocrew-seed does this too on
  # every start.)
  echo "not writable; re-owning $WORKSPACE to $CUID:$CGID"
  chown "$CUID:$CGID" "$WORKSPACE" || true
fi
if write_ok; then
  echo "ok"
else
  warn "the container ($CUID:$CGID) can't write to $WORKSPACE (shows owner $(stat -c %u:%g "$WORKSPACE"), mode $(stat -c %a "$WORKSPACE"))."
  echo "If it's a mergerfs/fuse mount, check the folder's owner on each underlying"
  echo "branch (ls -ldn <branch>/$(basename "$WORKSPACE")) and that a branch has free space."
fi

step "kirocrew doctor"
in_crew kirocrew doctor || warn "doctor reported problems, see above"

step "Dashboard sign-in link (open within 5 minutes, through the tunnel)"
in_crew kirocrew token || warn "could not create a token; run: docker exec -it $CONTAINER kirocrew token"

if [[ -n $(git status --porcelain -- "$MODULE" scripts/setup-kirocrew.sh modules/homelab/default.nix modules/homelab/traefik.nix secrets/default.nix) ]]; then
  printf '\nNote: Kiro Crew config files have uncommitted changes here:\n'
  git status --short -- "$MODULE" scripts/setup-kirocrew.sh modules/homelab/default.nix modules/homelab/traefik.nix secrets/default.nix
fi

cat <<EOF

Done. On the Mac:

  1. In the Kiro Crew app: Settings -> Developer -> Gateway, turn off
     "Run a local gateway", then quit the app.
  2. Open the tunnel (or tick "Keep an SSH tunnel to this crew open" in the
     app's Add/Edit Remote Crew):
       ssh -fN -L $PORT:localhost:$PORT $SSH_TARGET
       curl -s http://localhost:$PORT/api/health   # expect {"ok": true, ...}
  3. Reopen the app. If it asks to sign in, open the link printed above, or get
     a fresh one:  ssh $SSH_TARGET sudo docker exec $CONTAINER kirocrew token
  4. Put repos for the agents in $WORKSPACE (~/code inside the container).

Crew state (sessions, memory, skills, schedules, kiro-cli login) lives on the
host in $DATA, so upgrades, rebuilds and re-runs of this script resume where
they left off.
EOF

if docker volume inspect kirocrew-home >/dev/null 2>&1; then
  cat <<EOF

The old kirocrew-home volume still exists; its data was copied to $DATA.
Once everything looks right you can drop it:  docker volume rm kirocrew-home
EOF
fi

cat <<EOF

Useful later:
  docker logs -f $CONTAINER
  systemctl restart $UNIT
  ./scripts/setup-kirocrew.sh --no-rebuild   # re-check / re-login
  Upgrade: docker pull ghcr.io/kirodotdev/kirocrew:stable && systemctl restart $UNIT
EOF
