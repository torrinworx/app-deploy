#!/usr/bin/env bash
# Runs once, as root, on a new droplet, before the first deploy to it: the packages the sites need,
# Node for the whole system, the firewall, fail2ban, automatic security updates, SSH by key alone,
# a capped journal and swap. Idempotent: a second run changes nothing. setup.sh then does each
# site's part on every deploy.
#
# Usage: provision.sh <the public key file root signs in with>
set -euo pipefail

KEY="${1:?the public key file root signs in with}"
# One key: the order is root by the laptop's key alone, so a file holding more is refused.
[[ "$(grep -cvE '^[[:space:]]*(#|$)' "$KEY")" == 1 ]] || { echo "provision: $KEY must hold exactly one key" >&2; exit 1; }
NODE_VERSION=v26.13.1
NODE_SHA256=5c063e46bab0fbc1c17cc445d7ff129cbdcd0471be6ed83b6ab864f8143bc864

export DEBIAN_FRONTEND=noninteractive
# A new droplet runs its own first-boot updates, holding apt's lock for a few minutes.
cloud-init status --wait > /dev/null 2>&1 || true
apt-get -o DPkg::Lock::Timeout=600 update -qq
apt-get -o DPkg::Lock::Timeout=600 install -y -qq nginx certbot postgresql sqlite3 ufw fail2ban unattended-upgrades jq curl xz-utils unzip

# Node from nodejs.org, checked against its published sum, for every user: a site's user has no nvm.
if [[ "$(/usr/local/bin/node -v 2>/dev/null)" != "$NODE_VERSION" ]]; then
	tarball="node-${NODE_VERSION}-linux-x64.tar.xz"
	curl -fsSLo "/tmp/$tarball" "https://nodejs.org/dist/${NODE_VERSION}/$tarball"
	echo "$NODE_SHA256  /tmp/$tarball" | sha256sum -c --quiet
	tar --no-same-owner -xJf "/tmp/$tarball" -C /opt
	rm "/tmp/$tarball"
	for bin in node npm npx; do ln -sfn "/opt/node-${NODE_VERSION}-linux-x64/bin/$bin" "/usr/local/bin/$bin"; done
fi

# Root signs in by this key and nothing else. Every other key is removed.
install -d -m 700 /root/.ssh
install -m 600 "$KEY" /root/.ssh/authorized_keys
cat > /etc/ssh/sshd_config.d/10-keys-only.conf <<'EOF'
# Keys only: no password logins, and root by key alone.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
# cloud-init's file says yes to passwords and is read after ours on some images, so it goes.
rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf
sshd -t
systemctl reload ssh

# A request for a name no site serves gets no answer (444), on 80 and 443, not Ubuntu's welcome page.
rm -f /etc/nginx/sites-enabled/default
if [[ ! -f /etc/nginx/ssl/default.crt ]]; then
	install -d -m 700 /etc/nginx/ssl
	openssl req -x509 -nodes -newkey rsa:2048 -days 3650 -subj /CN=default -keyout /etc/nginx/ssl/default.key -out /etc/nginx/ssl/default.crt 2> /dev/null
fi
cat > /etc/nginx/conf.d/000-catchall.conf <<'EOF'
server {
  listen 80 default_server;
  listen [::]:80 default_server;
  server_name _;
  return 444;
}

server {
  listen 443 ssl default_server;
  listen [::]:443 ssl default_server;
  server_name _;
  ssl_certificate     /etc/nginx/ssl/default.crt;
  ssl_certificate_key /etc/nginx/ssl/default.key;
  return 444;
}
EOF
nginx -t 2> /dev/null
systemctl reload nginx

ufw default deny incoming > /dev/null
ufw default allow outgoing > /dev/null
for port in 22/tcp 80/tcp 443/tcp; do ufw allow "$port" > /dev/null; done
ufw --force enable > /dev/null

cat > /etc/fail2ban/jail.d/sshd.local <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
systemctl enable --now fail2ban > /dev/null 2>&1
systemctl reload fail2ban

# Security updates install on their own. A kernel or libc fix takes effect only after a restart, so
# the droplet restarts itself when an update asks for one, at 09:00 UTC, early morning in North
# America, when the fewest people are on the sites. The clock stays on UTC, because the
# sites' own code and logs read it.
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
cat > /etc/apt/apt.conf.d/52unattended-upgrades-reboot <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "09:00";
EOF

mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=500M\n' > /etc/systemd/journald.conf.d/size.conf
systemctl restart systemd-journald

if ! swapon --show --noheadings | grep -q /swapfile; then
	fallocate -l 2G /swapfile
	chmod 600 /swapfile
	mkswap /swapfile > /dev/null
	swapon /swapfile
	grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "provision: node $(/usr/local/bin/node -v), $(ufw status | head -n 1), fail2ban $(systemctl is-active fail2ban), $(grep -cvE '^[[:space:]]*(#|$)' /root/.ssh/authorized_keys) root key"
