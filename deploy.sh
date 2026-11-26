#!/usr/bin/env bash
# Build here, ship the zip, let setup.sh do the rest on the droplet. Run from the app
# (npm run deploy); deploy.conf in the app root names it.
#
# After setup.sh restarts the service this polls the app's /api/health until the build answering
# is the one it shipped, and exits nonzero if that does not happen inside the wait. The service
# runs `npm i` before it starts, so the first answers are the old process or nothing at all; a 200
# is not enough on its own, because a wrong build answers 200 too. With ROLLBACK=1 a failed
# verification puts back the release setup.sh kept (KEEP_PREVIOUS=1); without it, the build stays in
# place and a message says so.
#
# DRY_RUN=1 builds for real and then plays the droplet in a scratch directory (DROPLET_ROOT): every
# ssh, scp and curl this runs, and every systemctl, nginx, certbot and apt-get setup.sh runs, is
# printed and logged instead of sent. Nothing leaves this machine.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE/.."
ENV_REQUIRED=()
SETUP_PASS=()
. ./deploy.conf
[[ -z "${DEPLOY_HOOK:-}" ]] || . "./$DEPLOY_HOOK"

if [[ "${DRY_RUN:-}" == "1" ]]; then
	export DROPLET_ROOT="${DROPLET_ROOT:-$(mktemp -d)}"
	export DRY_RUN_LOG="${DRY_RUN_LOG:-$DROPLET_ROOT/commands.log}"
	export PATH="$HERE/dry-run:$PATH"
	mkdir -p "$DROPLET_ROOT"/etc/{systemd/system,nginx/sites-available,nginx/sites-enabled,letsencrypt} "$DROPLET_ROOT/tmp" "$DROPLET_ROOT/var/www/$DOMAIN"
	# A droplet keeps its own .env for an app that ships none, and setup.sh needs a PORT in it.
	[[ -n "${PROD_ENV_FILE:-}" || -f "$DROPLET_ROOT/var/www/$DOMAIN/.env" ]] || echo "PORT=3000" > "$DROPLET_ROOT/var/www/$DOMAIN/.env"
fi

: "${SSH_HOST:?deploy.conf gives no SSH_HOST}"
HEALTH_URL="${HEALTH_URL:-https://$DOMAIN/api/health}"
SSH=(ssh -o StrictHostKeyChecking=accept-new)
SCP=(scp -o StrictHostKeyChecking=accept-new)

if [[ -n "${PROD_ENV_FILE:-}" && ! -f "$PROD_ENV_FILE" ]]; then
	echo "ERROR: $PROD_ENV_FILE not found. Copy .env.production.example to $PROD_ENV_FILE and fill it in." >&2
	exit 1
fi

# The build stamps the commit, so an uncommitted tree would ship under a name that does not describe
# it.
if [[ "${REQUIRE_CLEAN:-}" == "1" && -n "$(git status --porcelain 2>/dev/null)" ]]; then
	if [[ "${ALLOW_DIRTY:-}" == "1" ]]; then
		echo ">> WARNING: working tree is dirty (ALLOW_DIRTY=1, continuing)." >&2
	else
		echo "ERROR: working tree is dirty. Commit or stash first, or set ALLOW_DIRTY=1 to override." >&2
		exit 1
	fi
fi

# Every key the committed example names must be in the env file, so a newly required secret is not
# missing on the droplet; the ENV_REQUIRED ones must also have a value. Names only, never values.
if [[ -n "${ENV_EXAMPLE:-}" && -f "$ENV_EXAMPLE" ]]; then
	missing=""
	while IFS= read -r line; do
		key="${line%%=*}"
		grep -qE "^${key}=" "$PROD_ENV_FILE" || missing="$missing $key"
	done < <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$ENV_EXAMPLE")
	if [[ -n "$missing" ]]; then
		echo "ERROR: $PROD_ENV_FILE is missing keys present in $ENV_EXAMPLE:$missing" >&2
		exit 1
	fi
fi
for key in "${ENV_REQUIRED[@]}"; do
	if [[ -z "$( (grep -E "^${key}=" "$PROD_ENV_FILE" || true) | tail -n1 | cut -d'=' -f2- | tr -d '[:space:]')" ]]; then
		echo "ERROR: $key is present but EMPTY in $PROD_ENV_FILE. See ${ENV_EXAMPLE:-the example}." >&2
		exit 1
	fi
done

if declare -F preflight > /dev/null; then preflight; fi

# The app's definition of done, so a red build does not ship. SKIP_TESTS=1 skips it.
if [[ -n "${GATE:-}" ]]; then
	if [[ "${SKIP_TESTS:-}" == "1" ]]; then
		echo ">> Skipping the gate (SKIP_TESTS=1)." >&2
	else
		echo ">> Running the gate ($GATE) ..."
		eval "$GATE"
	fi
fi

echo ">> Checking SSH access to $SSH_HOST ..."
if ! "${SSH[@]}" -o BatchMode=yes -o ConnectTimeout=10 "$SSH_HOST" 'true' 2>/dev/null; then
	echo "ERROR: cannot SSH to '$SSH_HOST'. Check your key / ~/.ssh/config." >&2
	exit 1
fi

export BUILD_ID="$(git rev-parse --short HEAD 2>/dev/null || echo nogit)-$(date -u +%Y%m%d%H%M%S)"

if declare -F before_build > /dev/null; then before_build; fi
echo ">> Building locally (build $BUILD_ID) ..."
bash "$HERE/build.sh"
[[ -f ./build.zip ]] || { echo "ERROR: build.zip was not produced by the build." >&2; exit 1; }
if declare -F after_build > /dev/null; then after_build; fi

# Named for the app as well as the build: more than one app shares a droplet.
echo ">> Shipping build $BUILD_ID to $SSH_HOST ..."
"${SSH[@]}" "$SSH_HOST" "mkdir -p /var/www/$DOMAIN /var/www/downloads"
if declare -F ship_env > /dev/null; then ship_env
# The env file holds the app's secrets and only root's systemd reads it. Piped under umask 077, a new
# file is owner-only from the moment it exists; scp gave it the laptop file's mode until the chmod.
elif [[ -n "${PROD_ENV_FILE:-}" ]]; then "${SSH[@]}" "$SSH_HOST" "umask 077; cat > /var/www/$DOMAIN/.env" < "$PROD_ENV_FILE"; fi
# An env file a hook ships, or one from before, may still be 644.
"${SSH[@]}" "$SSH_HOST" "if [ -e /var/www/$DOMAIN/.env ]; then chmod 600 /var/www/$DOMAIN/.env; fi"
"${SCP[@]}" ./build.zip "$SSH_HOST:/var/www/downloads/$DOMAIN-$BUILD_ID.zip"

# SETUP_PASS names local variables setup.sh also gets. REMOTE_HOOK is a file of the app's that runs
# on the droplet right after setup.sh, with its exit code in setup_rc; without one, a failed setup.sh
# ends the deploy here.
pass=""
for name in "${SETUP_PASS[@]}"; do pass+=" $name='${!name:-}'"; done
[[ -z "${REMOTE_HOOK:-}" ]] || pass+=" REMOTE_HOOK=1"
echo ">> Running setup on $SSH_HOST ..."
{ cat <<'REMOTE'
set -euo pipefail
ZIP="/var/www/downloads/${DOMAIN}-${BUILD_ID}.zip"
DIR="/var/www/downloads/${DOMAIN}-${BUILD_ID}"
TMP="$(mktemp)"

rm -rf "$DIR"
mkdir -p "$DIR"
unzip -o -qq "$ZIP" -d "$DIR"
rm -f "$ZIP"

if [[ ! -f "$DIR/setup.sh" ]]; then
	echo "ERROR: setup.sh missing in build artifact" >&2
	exit 1
fi

# setup.sh moves $DIR/* into the deploy dir, so run it from a copy outside $DIR.
mv "$DIR/setup.sh" "$TMP"
chmod +x "$TMP"
setup_rc=0
"$TMP" "$DIR" || setup_rc=$?
[[ $setup_rc -eq 0 || -n "${REMOTE_HOOK:-}" ]] || exit $setup_rc
rm -f "$TMP"
REMOTE
[[ -z "${REMOTE_HOOK:-}" ]] || cat "./$REMOTE_HOOK"
} | "${SSH[@]}" "$SSH_HOST" "DOMAIN='$DOMAIN' BUILD_ID='$BUILD_ID'$pass bash -s"

# The build that answers, read off the body; empty when nothing answers or the body is not the
# health answer (a shell served for an unknown URL is a 200 with HTML in it). Asked over HTTPS
# first and over plain HTTP when that answers nothing.
RESOLVE=()
[[ -z "${HEALTH_RESOLVE:-}" ]] || RESOLVE=(--resolve "$DOMAIN:443:$HEALTH_RESOLVE" --resolve "$DOMAIN:80:$HEALTH_RESOLVE")
answering() {
	local url live
	for url in "$HEALTH_URL" "${HEALTH_URL/https:/http:}"; do
		live="$(curl -s -m 5 "${RESOLVE[@]}" "$url" | node --input-type=module -e '
			let raw = "";
			for await (const chunk of process.stdin) raw += chunk;
			try { const body = JSON.parse(raw); console.log(body.ok === true && typeof body.info?.build === "string" ? body.info.build : ""); }
			catch { console.log(""); }
		')"
		if [[ -n "$live" ]]; then echo "$live"; return; fi
	done
	echo ""
}

echo "waiting for $BUILD_ID at $HEALTH_URL"
for attempt in $(seq 1 90); do
	live="$(answering || true)"
	if [[ "$live" == "$BUILD_ID" ]]; then
		echo "deployed $BUILD_ID"
		[[ "${DRY_RUN:-}" != "1" ]] || echo "dry run: the droplet was played in $DROPLET_ROOT, every command is in $DRY_RUN_LOG"
		exit 0
	fi
	sleep 2
done
echo "not verified: $HEALTH_URL answers build '${live:-nothing}', not $BUILD_ID" >&2
if [[ "${ROLLBACK:-}" == "1" ]]; then
	echo "rolling back to the release setup.sh kept" >&2
	if [[ "${SWAP:-}" == "1" ]]; then "${SSH[@]}" "$SSH_HOST" "bash /var/www/$DOMAIN/rollback.sh"; exit 1; fi
	"${SSH[@]}" "$SSH_HOST" "set -e; systemctl stop ${SERVICE:-$DOMAIN}; if [[ -d /var/www/$DOMAIN/deploy.prev ]]; then rm -rf /var/www/$DOMAIN/deploy; mv /var/www/$DOMAIN/deploy.prev /var/www/$DOMAIN/deploy; fi; systemctl start ${SERVICE:-$DOMAIN}; journalctl -u ${SERVICE:-$DOMAIN} -n 40 --no-pager"
fi
exit 1
