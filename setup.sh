#!/usr/bin/env bash
# Runs on the droplet, once per deploy, from the unzipped build: the service unit, the nginx site
# and the certificate. deploy.conf beside it names the app. Idempotent: a second run over the same
# droplet changes nothing but the build in place.
set -euo pipefail

BUILD_DIR="${1:-}"
if [[ -z "$BUILD_DIR" || ! -d "$BUILD_DIR" ]]; then
	echo "Usage: $0 /path/to/build-dir"
	exit 1
fi

# Empty on the droplet. A dry run (deploy.sh with DRY_RUN=1) plays the droplet in a scratch
# directory, and every path this script touches is under it.
R="${DROPLET_ROOT:-}"

NGINX_SERVER_EXTRA=""
NGINX_PROXY_EXTRA=""
NGINX_SSL="    include /etc/letsencrypt/options-ssl-nginx.conf;
    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;"
# The visitor's address as nginx saw it, never an address the visitor claims.
NGINX_XFF='$remote_addr'
# nginx.conf turns gzip on but compresses only HTML, so a TLS site adds the bundle, the styles,
# the data and the feeds. A hook's write_tls_site can use it; NGINX_GZIP="" in deploy.conf drops it.
NGINX_GZIP="
    gzip_types text/plain text/css text/javascript application/javascript application/json image/svg+xml application/xml application/rss+xml application/atom+xml application/feed+json;
    gzip_vary on;"
UNIT_AFTER=network.target
UNIT_UNIT_EXTRA=""
UNIT_SERVICE_EXTRA=""
BACKUPS=()
NVM_NODE=25
SITE_USER=""
SITE_WRITABLE=()
. "$BUILD_DIR/deploy.conf"
[[ -z "${SETUP_HOOK:-}" ]] || . "$BUILD_DIR/$SETUP_HOOK"
# Checked before anything stops, so a refused deploy leaves the site serving.
if [[ -n "$SITE_USER" ]]; then
	if [[ -n "$NVM_NODE" ]]; then
		echo "ERROR: SITE_USER needs NVM_NODE=\"\": root's nvm is not the user's" >&2
		exit 1
	fi
	# The release is root's, so an install the service would run at start as the user cannot write it.
	if [[ -z "${SETUP_INSTALL:-}" ]]; then
		echo "ERROR: SITE_USER needs SETUP_INSTALL: the release is root's, so the dependencies go in here" >&2
		exit 1
	fi
	for dir in "${SITE_WRITABLE[@]}"; do
		# systemd splits ReadWritePaths on spaces, and an empty entry would chown from the root down.
		if [[ ! "$dir" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
			echo "ERROR: SITE_WRITABLE entry [$dir] is not an absolute path of plain characters" >&2
			exit 1
		fi
	done
fi

SERVICE="${SERVICE:-$DOMAIN}"
: "${EMAIL:?deploy.conf gives no EMAIL, the address certbot registers the certificate under}"
DEPLOY_DIR="/var/www/${DOMAIN}/deploy"
ENV_FILE="/var/www/${DOMAIN}/.env"
WEBROOT="/var/www/${DOMAIN}/html"
NGINX_SITE_AVAILABLE="/etc/nginx/sites-available/${DOMAIN}"
NGINX_SITE_ENABLED="/etc/nginx/sites-enabled/${DOMAIN}"
CERT_LIVE_DIR="/etc/letsencrypt/live/${DOMAIN}"
PREV_DIR="${DEPLOY_DIR}.prev"
# NGINX_HARDEN=1: nginx restarts when it dies, and a reload also starts a stopped one.
NGINX_RELOAD=reload
[[ "${NGINX_HARDEN:-}" != "1" ]] || NGINX_RELOAD=reload-or-restart
# HTTP/2 for a TLS site, on the line nginx reads from 1.25.1; an older nginx fails its config test
# on that line, so it keeps HTTP/1.1. It goes at the end of a listen line, and a hook's TLS block can use it.
NGINX_HTTP2=""
if printf '%s\n' 1.25.1 "$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')" | sort -V -C 2>/dev/null; then NGINX_HTTP2=$'\n    http2 on;'; fi

# The setup hook's steps, where it has them: before_stop, before_release (the service is stopped),
# after_install (the release is in place with its dependencies), after_service, write_tls_site.
if declare -F before_stop > /dev/null; then before_stop; fi

# SWAP=1: the release goes up beside the one serving, in slot a or b on its own port, and nothing stops
# until it has passed. /var/www/<domain>/live names the slot serving and deploy is a link to it, so a
# path through deploy still works. Slot a takes PORT and slot b PORT + 1.
BASE="/var/www/${DOMAIN}"
RELEASE_DIR="$DEPLOY_DIR"
if [[ "${SWAP:-}" == "1" ]]; then
	LIVE="$(cat "$R$BASE/live" 2>/dev/null || true)"
	NEXT=b
	[[ "$LIVE" != "b" ]] || NEXT=a
	RELEASE_DIR="$BASE/$NEXT"
	# A deploy that died part way may have left this slot running.
	systemctl stop "${SERVICE}@${NEXT}" 2>/dev/null || true
	rm -rf "$R$RELEASE_DIR"
	mkdir -p "$R$RELEASE_DIR"
	shopt -s dotglob nullglob
	mv "$BUILD_DIR"/* "$R$RELEASE_DIR"/ || echo "no files to move from $BUILD_DIR"
	# KEEP_ASSETS: an open tab still asks for the files its build named. The release leaving keeps all of
	# its own, whatever their age, counted from today. What it carried itself goes after two weeks.
	if [[ -n "${KEEP_ASSETS:-}" ]]; then
		ls -A "$R$RELEASE_DIR/$KEEP_ASSETS" 2>/dev/null > "$R$RELEASE_DIR/.own-assets" || true
		if [[ -d "$R$DEPLOY_DIR/$KEEP_ASSETS" ]]; then
			mkdir -p "$R$RELEASE_DIR/$KEEP_ASSETS"
			for file in "$R$DEPLOY_DIR/$KEEP_ASSETS"/*; do
				name="$(basename "$file")"
				[[ ! -e "$R$RELEASE_DIR/$KEEP_ASSETS/$name" ]] || continue
				if [[ ! -f "$R$DEPLOY_DIR/.own-assets" ]] || grep -qxF "$name" "$R$DEPLOY_DIR/.own-assets"; then
					cp "$file" "$R$RELEASE_DIR/$KEEP_ASSETS/$name"
				elif [[ -n "$(find "$file" -mtime -14)" ]]; then
					cp -a "$file" "$R$RELEASE_DIR/$KEEP_ASSETS/$name"
				fi
			done
		fi
	fi
else
	systemctl stop "$SERVICE" || echo "skipped stop $SERVICE"

	if declare -F before_release > /dev/null; then before_release; fi

	# KEEP_PREVIOUS=1 keeps the release this replaces in deploy.prev, with its node_modules, for a
	# rollback (deploy.sh's, with ROLLBACK=1). One is kept. The first deploy has none to keep. A hook sets
	# SKIP_ROTATE=1 when deploy.prev must stay as it is.
	SWAPPED=0
	if [[ "${KEEP_PREVIOUS:-}" == "1" ]]; then
		if [[ "${SKIP_ROTATE:-}" != "1" && -d "$R$DEPLOY_DIR" && -n "$(ls -A "$R$DEPLOY_DIR" 2>/dev/null)" ]]; then
			rm -rf "$R$PREV_DIR"
			mv "$R$DEPLOY_DIR" "$R$PREV_DIR"
			SWAPPED=1
		fi
		mkdir -p "$R$DEPLOY_DIR"
	else
		mkdir -p "$R$DEPLOY_DIR"
		rm -rf "$R$DEPLOY_DIR"/*
	fi
	shopt -s dotglob nullglob
	mv "$BUILD_DIR"/* "$R$DEPLOY_DIR"/ || echo "no files to move from $BUILD_DIR"
fi

if [[ ! -f "$R$RELEASE_DIR/run.sh" ]]; then
	echo "ERROR: $RELEASE_DIR/run.sh not found"
	exit 1
fi
chmod +x "$R$RELEASE_DIR/run.sh"

# SITE_USER: the service and its nightly jobs run as this user, which may write only the paths in
# SITE_WRITABLE. The release stays root's, so the app cannot change its own code. systemd reads the
# env file before it drops to the user, so the file stays root's too.
UNIT_USER=""
if [[ -n "$SITE_USER" ]]; then
	id -u "$SITE_USER" > /dev/null 2>&1 || useradd --system --no-create-home --home-dir "$BASE" --shell /usr/sbin/nologin "$SITE_USER"
	for dir in "${SITE_WRITABLE[@]}"; do
		mkdir -p "$R$dir"
		chown -RH "$SITE_USER:$SITE_USER" "$R$dir"
	done
	UNIT_USER="User=${SITE_USER}
Group=${SITE_USER}
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes"
	(( ${#SITE_WRITABLE[@]} == 0 )) || UNIT_USER+="
ReadWritePaths=${SITE_WRITABLE[*]}"
fi

# SETUP_INSTALL installs the dependencies once, here, rather than on every start of the service,
# which took 20 to 30 seconds and raced the health poll. node_modules stays inside the release, so
# deploy.prev keeps its own and a rollback starts at once.
if [[ -n "${SETUP_INSTALL:-}" ]]; then
	echo ">> Installing production deps in $RELEASE_DIR ..."
	if [[ -n "$NVM_NODE" ]]; then
		. ~/.nvm/nvm.sh
		nvm use "$NVM_NODE"
	fi
	( cd "$R$RELEASE_DIR" && eval "$SETUP_INSTALL" )
fi

if declare -F after_install > /dev/null; then after_install; fi

# The port is the one thing the droplet decides: PORT=<n> in the site's .env, which the unit
# loads and nginx proxies to.
if [[ ! -f "$R$ENV_FILE" ]]; then
	echo "ERROR: $ENV_FILE not found; write PORT=<n> there first"
	exit 1
fi
PORT=$(grep -E '^PORT=' "$R$ENV_FILE" | tail -n1 | cut -d'=' -f2- || true)
if [[ -z "${PORT:-}" ]]; then
	echo "ERROR: PORT is empty or not set in $ENV_FILE"
	exit 1
fi

# 127.0.0.1, not localhost: nginx tries [::1] first, where no app listens, and after a restart it
# marks that address down and answers 502 for several seconds.
PROXY_TO="127.0.0.1:${PORT}"
if [[ "${SWAP:-}" == "1" ]]; then
	UPSTREAM="${DOMAIN//./_}_app"
	UPSTREAM_FILE="/etc/nginx/conf.d/${DOMAIN}-upstream.conf"
	PROXY_TO="$UPSTREAM"
	slot_port() { if [[ "$1" == "b" ]]; then echo $((PORT + 1)); else echo "$PORT"; fi; }
	mkdir -p "$R$(dirname "$UPSTREAM_FILE")"
	point_nginx() { printf 'upstream %s {\n    server 127.0.0.1:%s;\n}\n' "$UPSTREAM" "$1" | tee "$R$UPSTREAM_FILE" > /dev/null; }
	NEXT_PORT="$(slot_port "$NEXT")"
	echo "PORT=$(slot_port a)" > "$R$BASE/a.env"
	echo "PORT=$(slot_port b)" > "$R$BASE/b.env"
	cat << EOF | tee "$R/etc/systemd/system/${SERVICE}@.service" > /dev/null
[Unit]
Description=${DOMAIN} slot %i
After=${UNIT_AFTER}
${UNIT_UNIT_EXTRA}
[Service]
Type=simple
ExecStart=${BASE}/%i/run.sh
WorkingDirectory=${BASE}/%i
Restart=always
EnvironmentFile=${ENV_FILE}
EnvironmentFile=${BASE}/%i.env
${UNIT_USER}
${UNIT_SERVICE_EXTRA}
[Install]
WantedBy=multi-user.target
EOF
else
cat << EOF | tee "$R/etc/systemd/system/${SERVICE}.service" > /dev/null
[Unit]
Description=${DOMAIN}
After=${UNIT_AFTER}
${UNIT_UNIT_EXTRA}
[Service]
Type=simple
ExecStart=${DEPLOY_DIR}/run.sh
WorkingDirectory=${DEPLOY_DIR}
Restart=always
EnvironmentFile=${ENV_FILE}
${UNIT_USER}
${UNIT_SERVICE_EXTRA}
[Install]
WantedBy=multi-user.target
EOF
fi

# BACKUPS: one nightly job per entry, "job|script|at|what|timer|after|wants|status". A oneshot
# service runs scripts/<script> from the release, a timer fires it at <at> UTC. Type=oneshot with no
# Restart=: a failed backup stays failed and shows in `systemctl --failed`. Persistent=true runs a
# night the box was off on the next boot. BACKUP_TIMEOUT bounds a run, because a oneshot unit has no
# start timeout and a hung one blocks every later run. With <status> (a file in the app's base
# directory) and no such file yet, the job runs once now, before the service is back.
backup_first=()
for entry in "${BACKUPS[@]}"; do
	IFS='|' read -r job script at what timer after wants status <<< "$entry"
	if [[ -n "$NVM_NODE" ]]; then
		exec_start="/bin/bash -lc '. ~/.nvm/nvm.sh && nvm use $NVM_NODE >/dev/null && node ${DEPLOY_DIR}/scripts/${script}'"
	else
		exec_start="$(command -v node) ${DEPLOY_DIR}/scripts/${script}"
	fi
	cat > "$R/etc/systemd/system/${SERVICE}-${job}.service" <<EOF
[Unit]
Description=${what}
After=${after}
Wants=${wants}

[Service]
Type=oneshot
${BACKUP_TIMEOUT:+TimeoutStartSec=$BACKUP_TIMEOUT
}WorkingDirectory=${DEPLOY_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${exec_start}
${UNIT_USER}
EOF
	cat > "$R/etc/systemd/system/${SERVICE}-${job}.timer" <<EOF
[Unit]
Description=${timer}

[Timer]
OnCalendar=*-*-* ${at}
RandomizedDelaySec=600
Persistent=true

[Install]
WantedBy=timers.target
EOF
	[[ -z "$status" || -f "$R/var/www/${DOMAIN}/$status" ]] || backup_first+=("$job")
done
if (( ${#BACKUPS[@]} )); then
	systemctl daemon-reload
	for entry in "${BACKUPS[@]}"; do
		job="${entry%%|*}"
		systemctl enable --now "${SERVICE}-${job}.timer" >/dev/null 2>&1 || \
			echo ">> WARNING: could not enable ${SERVICE}-${job}.timer" >&2
	done
	for job in "${backup_first[@]}"; do
		echo ">> First install: running ${SERVICE}-${job}.service once ..."
		systemctl start "${SERVICE}-${job}.service" || \
			echo ">> WARNING: the first ${job} run failed; see journalctl -u ${SERVICE}-${job}" >&2
	done
fi

systemctl daemon-reload
if [[ "${SWAP:-}" == "1" ]]; then
	# Until the swap, anything that stops this deploy leaves the old release serving and nginx on it.
	abandon() {
		echo "the new release did not go live, so ${LIVE:-the old release} keeps serving" >&2
		if [[ -n "$LIVE" ]]; then point_nginx "$(slot_port "$LIVE")"; else point_nginx "$PORT"; fi
		# A hook may have reloaded nginx onto the new release already.
		systemctl reload nginx || true
		systemctl stop "${SERVICE}@${NEXT}" || true
		# Gone, so rollback.sh can never put a refused release live.
		rm -rf "$R$RELEASE_DIR"
	}
	trap abandon EXIT
	systemctl start "${SERVICE}@${NEXT}"
	# The answer is read as JSON: its own top-level ok, and info.build naming this release. Matched as
	# text, an ok inside a check (a backup's status) passed a release whose own ok was false.
	answers=""
	for attempt in $(seq 1 "${SWAP_WAIT:-90}"); do
		answers="$(curl -s -m 3 "http://127.0.0.1:${NEXT_PORT}/api/health" || true)"
		printf '%s' "$answers" | python3 -c '
import json, sys
try: body = json.load(sys.stdin)
except ValueError: sys.exit(1)
info = body.get("info") if isinstance(body, dict) else None
sys.exit(0 if isinstance(body, dict) and body.get("ok") is True and (not sys.argv[1] or isinstance(info, dict) and info.get("build") == sys.argv[1]) else 1)
' "${BUILD_ID:-}" && break
		answers=""
		sleep 2
	done
	if [[ -z "$answers" ]]; then
		journalctl -u "${SERVICE}@${NEXT}" -n 40 --no-pager >&2 || true
		echo "ERROR: the new release never answered on port ${NEXT_PORT}" >&2
		exit 1
	fi
	# SWAP_CHECK runs in the release against SLOT_URL, and a failure ends the deploy here.
	if [[ -n "${SWAP_CHECK:-}" ]]; then
		(
			set +u
			[[ -z "$NVM_NODE" ]] || { . ~/.nvm/nvm.sh; nvm use "$NVM_NODE"; }
			cd "$R$RELEASE_DIR"
			SLOT_URL="http://127.0.0.1:${NEXT_PORT}" eval "$SWAP_CHECK"
		)
	fi
	point_nginx "$NEXT_PORT"
else
	systemctl enable "$SERVICE"
	systemctl restart "$SERVICE"
fi

if declare -F after_service > /dev/null; then after_service; fi

# --- nginx and the certificate ---------------------------------------------------------------

mkdir -p "$R$WEBROOT"

# The site over plain HTTP: the ACME challenge, and the proxy, so the service answers by name
# before there is a certificate and the challenge can reach the webroot.
write_http_site() {
	tee "$R$NGINX_SITE_AVAILABLE" > /dev/null <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    location /.well-known/acme-challenge/ {
        root ${WEBROOT};
    }

    location / {
        proxy_pass http://${PROXY_TO};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For ${NGINX_XFF};
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
	ln -sf "$NGINX_SITE_AVAILABLE" "$R$NGINX_SITE_ENABLED"
	nginx -t
	systemctl "$NGINX_RELOAD" nginx
}

if [[ ! -f "$R${CERT_LIVE_DIR}/fullchain.pem" || ! -f "$R${CERT_LIVE_DIR}/privkey.pem" ]]; then
	echo "no certificate for ${DOMAIN}, asking for one"
	write_http_site
	# The challenge needs the domain to resolve to this droplet. A deploy never reports success
	# while the site has no HTTPS, so a failed challenge stops it here; the next deploy asks again.
	if ! certbot certonly --webroot -w "$R${WEBROOT}" -d "${DOMAIN}" --email "${EMAIL}" --agree-tos --non-interactive --no-eff-email; then
		echo "ERROR: certbot could not issue a certificate for ${DOMAIN}; check that the domain resolves to this droplet" >&2
		exit 1
	fi
fi

# NGINX_SERVER_EXTRA and NGINX_PROXY_EXTRA come from deploy.conf or the setup hook: more locations
# or server settings, and more proxy settings for the site itself. NGINX_SSL replaces the two lines
# that take certbot's nginx settings, for a droplet without them. A hook's write_tls_site writes a
# site of its own instead.
if declare -F write_tls_site > /dev/null; then
	write_tls_site
else
tee "$R$NGINX_SITE_AVAILABLE" > /dev/null <<EOF
server {
    listen 443 ssl;${NGINX_HTTP2}
    server_name ${DOMAIN};

    # One JSON line per request for a stats loader, beside the default access log.
    # The stats_json log_format must be defined in nginx's http block; without it
    # nginx -t fails here, which is the right failure.
    access_log /var/log/nginx/${STATS_LOG} stats_json;

    ssl_certificate     ${CERT_LIVE_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_LIVE_DIR}/privkey.pem;
${NGINX_SSL}
${NGINX_GZIP}
${NGINX_SERVER_EXTRA}
    location / {
        proxy_pass http://${PROXY_TO};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For ${NGINX_XFF};
        proxy_set_header X-Forwarded-Proto \$scheme;
${NGINX_PROXY_EXTRA}        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}

server {
    listen 80;
    server_name ${DOMAIN};

    location /.well-known/acme-challenge/ {
        root ${WEBROOT};
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
fi

ln -sf "$NGINX_SITE_AVAILABLE" "$R$NGINX_SITE_ENABLED"

# Ubuntu's nginx unit has no Restart=, so a failed start (a resolver outage during an upgrade) leaves
# it down until someone notices. StartLimitIntervalSec=0 has systemd keep trying.
if [[ "${NGINX_HARDEN:-}" == "1" ]]; then
	mkdir -p "$R/etc/systemd/system/nginx.service.d"
	tee "$R/etc/systemd/system/nginx.service.d/restart.conf" > /dev/null <<'EOF'
[Unit]
StartLimitIntervalSec=0

[Service]
Restart=on-failure
RestartSec=10s
EOF
	systemctl daemon-reload
fi

nginx -t
[[ "${NGINX_HARDEN:-}" != "1" ]] || systemctl enable nginx > /dev/null 2>&1 || true
systemctl "$NGINX_RELOAD" nginx

# The swap itself was the reload above. Requests under way finish on the old release, then it stops.
if [[ "${SWAP:-}" == "1" ]]; then
	trap - EXIT
	# Named first: nginx is on this slot now, so whatever happens next, the next deploy must not take it.
	echo "$NEXT" > "$R$BASE/live"
	sleep "${SWAP_DRAIN:-2}"
	if [[ -n "$LIVE" ]]; then
		systemctl stop "${SERVICE}@${LIVE}" || echo ">> WARNING: could not stop ${SERVICE}@${LIVE}" >&2
		systemctl disable "${SERVICE}@${LIVE}" > /dev/null 2>&1 || true
	else
		# The first swap: the release in deploy becomes slot a, and the plain unit goes.
		systemctl stop "$SERVICE" || true
		systemctl disable "$SERVICE" > /dev/null 2>&1 || true
		rm -f "$R/etc/systemd/system/${SERVICE}.service"
		rm -rf "$R$BASE/a"
		if [[ -d "$R$DEPLOY_DIR" && ! -L "$R$DEPLOY_DIR" ]]; then mv "$R$DEPLOY_DIR" "$R$BASE/a"; fi
		systemctl daemon-reload
	fi
	systemctl enable "${SERVICE}@${NEXT}" > /dev/null 2>&1
	ln -sfn "$NEXT" "$R$DEPLOY_DIR.new"
	mv -T "$R$DEPLOY_DIR.new" "$R$DEPLOY_DIR"
	# rollback.sh puts the other slot back the same way: it starts, answers, nginx moves, this one stops.
	cat > "$R$BASE/rollback.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
live="\$(cat ${BASE}/live)"
back=a; port=${PORT}
if [[ "\$live" == a ]]; then back=b; port=$((PORT + 1)); fi
[[ -x ${BASE}/\$back/run.sh ]] || { echo "no release in slot \$back" >&2; exit 1; }
systemctl start ${SERVICE}@\$back
for attempt in \$(seq 1 45); do
	if curl -s -m 3 http://127.0.0.1:\$port/api/health | python3 -c '
import json, sys
try: body = json.load(sys.stdin)
except ValueError: sys.exit(1)
sys.exit(0 if isinstance(body, dict) and body.get("ok") is True else 1)
'; then
		printf 'upstream ${UPSTREAM} {\\n    server 127.0.0.1:%s;\\n}\\n' "\$port" > ${UPSTREAM_FILE}
		nginx -t
		systemctl reload nginx
		sleep 2
		systemctl stop ${SERVICE}@\$live
		systemctl disable ${SERVICE}@\$live
		systemctl enable ${SERVICE}@\$back
		ln -sfn \$back ${DEPLOY_DIR}.new
		mv -T ${DEPLOY_DIR}.new ${DEPLOY_DIR}
		echo "\$back" > ${BASE}/live
		echo "slot \$back is live"
		exit 0
	fi
	sleep 2
done
systemctl stop ${SERVICE}@\$back
echo "slot \$back never answered, so slot \$live keeps serving" >&2
exit 1
EOF
	chmod +x "$R$BASE/rollback.sh"
fi
