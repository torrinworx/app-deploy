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
NGINX_XFF='$proxy_add_x_forwarded_for'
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
. "$BUILD_DIR/deploy.conf"
[[ -z "${SETUP_HOOK:-}" ]] || . "$BUILD_DIR/$SETUP_HOOK"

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

if [[ ! -f "$R$DEPLOY_DIR/run.sh" ]]; then
	echo "ERROR: $DEPLOY_DIR/run.sh not found"
	exit 1
fi
chmod +x "$R$DEPLOY_DIR/run.sh"

# SETUP_INSTALL installs the dependencies once, here, rather than on every start of the service,
# which took 20 to 30 seconds and raced the health poll. node_modules stays inside the release, so
# deploy.prev keeps its own and a rollback starts at once.
if [[ -n "${SETUP_INSTALL:-}" ]]; then
	echo ">> Installing production deps in $DEPLOY_DIR ..."
	if [[ -n "$NVM_NODE" ]]; then
		. ~/.nvm/nvm.sh
		nvm use "$NVM_NODE"
	fi
	( cd "$R$DEPLOY_DIR" && eval "$SETUP_INSTALL" )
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
${UNIT_SERVICE_EXTRA}
[Install]
WantedBy=multi-user.target
EOF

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
		exec_start="/usr/bin/node ${DEPLOY_DIR}/scripts/${script}"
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
systemctl enable "$SERVICE"
systemctl restart "$SERVICE"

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
        proxy_pass http://localhost:${PORT};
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
        proxy_pass http://localhost:${PORT};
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
