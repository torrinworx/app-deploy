# app-deploy

The build, deploy and setup scripts for aweft apps, kept once instead of once per app. Outside aweft on purpose: the library knows no hosts.

- `build.sh`: the app's steps around vite, a trimmed copy of the app, the stack's source, a deploy
  manifest and `run.sh`, zipped into the app's `build.zip` with `setup.sh` and `deploy.conf`.
- `deploy.sh`: the env and gate checks, an ssh preflight, the build, the zip shipped, `setup.sh` run
  on the droplet, then `/api/health` polled until it names the build just shipped (exit 1 if it
  never does, after putting the previous release back when the app asks for that).
- `setup.sh`: runs on the droplet. The release (and the one before it), the dependencies, the
  systemd unit, the nightly backups, the certificate, the nginx site.
- `provision.sh`: runs once, as root, on a new droplet before its first deploy: the packages, Node for
  every user (no nvm), ufw (22, 80, 443), fail2ban, automatic security updates, SSH by one root key
  alone, a 500 MB journal and 2 GB of swap. It makes no site user (`setup.sh` does, from `SITE_USER`),
  no database or role, and no backup or stats user.
- `dry-run/`: what stands in for ssh, scp, curl, systemctl, nginx, certbot and apt-get during a dry
  run; `dry-run/on-droplet/` does the same for what setup.sh runs on the droplet (npm, node, nvm,
  useradd and the like).

## How an app reaches it

Each app has this repo as a git submodule at `app-deploy/`, beside `aweft/`, and its `package.json`
runs `bash app-deploy/build.sh` and `bash app-deploy/deploy.sh`. A submodule pins the scripts per
app, so a change here reaches an app only when its pin moves, and `git clone --recurse-submodules`
gives a fresh checkout everything, as it already does for aweft. The droplet needs nothing from
here: `setup.sh` and `deploy.conf` travel inside the zip.

## deploy.conf

A bash file in the app root, sourced by all three scripts (so values only):

| Key | Used by | Meaning |
|---|---|---|
| `DOMAIN` | all | Names the nginx site, `/var/www/<domain>`, the unit (unless `SERVICE`), the zip |
| `SSH_HOST` | deploy | Where to ship |
| `ENTRY` | build | The server file `run.sh` starts |
| `BEFORE_VITE`, `AFTER_VITE` | build | Commands run around `vite build` |
| `SHIP` | build | Paths (globs allowed) copied into the zip as they are laid out here |
| `STATS_LOG` | setup | The JSON access log file under `/var/log/nginx` |
| `PROD_ENV_FILE` | deploy | A local env file shipped to the droplet's `.env`; unset means the droplet keeps its own |
| `HEALTH_RESOLVE` | deploy | An IP the health poll resolves `DOMAIN` to instead of DNS |
| `REQUIRE_CLEAN_AWEFT` | build | `1` refuses a dirty aweft submodule (`ALLOW_DIRTY=1` overrides) |
| `NGINX_SERVER_EXTRA`, `NGINX_PROXY_EXTRA` | setup | Lines added to the TLS server block and to its `location /` |
| `SETUP_HOOK` | setup | A file shipped in the zip and sourced by `setup.sh`; `after_service()` runs after the restart |
| `DEPLOY_HOOK` | deploy | A file sourced by `deploy.sh`; `preflight()` runs before the gate, `before_build()` and `after_build()` around the build, `ship_env()` in place of copying `PROD_ENV_FILE` |
| `REQUIRE_CLEAN` | deploy | `1` refuses an uncommitted tree (`ALLOW_DIRTY=1` overrides) |
| `ENV_EXAMPLE`, `ENV_REQUIRED` | deploy | Every key the example names must be in `PROD_ENV_FILE`; the `ENV_REQUIRED` ones must have a value |
| `GATE` | deploy | A command run before anything else touches the droplet (`SKIP_TESTS=1` skips it) |
| `SETUP_PASS` | deploy | Names of local variables passed on to `setup.sh` |
| `REMOTE_HOOK` | deploy | A file run on the droplet right after `setup.sh`, with its exit code in `setup_rc`, which then decides the deploy's outcome |
| `KEEP_PREVIOUS` | setup | `1` keeps the release it replaces in `deploy.prev`, with its `node_modules` |
| `ROLLBACK` | deploy | `1` puts the release before back when the health poll never names the build: `deploy.prev`, or with `SWAP` the other slot through `rollback.sh` |
| `SETUP_INSTALL` | build, setup | The install command `setup.sh` runs in the release; `run.sh` then installs nothing |
| `NVM_NODE` | build, setup | The nvm node version (25); empty means the droplet's own `node` on the PATH |
| `SITE_USER` | setup | The user the unit and its nightly jobs run as, made when missing, with systemd's hardening (`ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `NoNewPrivileges` and the rest). The release and the env file stay root's, so the app reads its code and cannot change it. Needs `NVM_NODE=""` and `SETUP_INSTALL` (the release is root's, so the service cannot install at start), refused before anything stops otherwise |
| `SITE_WRITABLE` | setup | A bash list of the paths a `SITE_USER` may write, `SITE_WRITABLE=(/var/lib/myapp)` (`ReadWritePaths`), made and given to the user on every deploy (a link gives the folder it points at), each an absolute path of plain characters; everything else on the disk is read-only to it, apart from a private `/tmp` |
| `RUN_SH` | build | The app's own `run.sh`, shipped in place of the one written here |
| `MANIFEST` | build | `full` ships the app's `package.json` and lock instead of the trimmed manifest |
| `AFTER_SHIP` | build | Commands run once the trimmed copy and the stack are in `build/` |
| `BACKUPS`, `BACKUP_TIMEOUT` | setup | Nightly oneshot jobs, one per `job\|script\|at\|what\|timer\|after\|wants\|status` entry; `status` names a file whose absence runs the job once at install |
| `SERVICE`, `EMAIL` | setup | The unit's name (default `DOMAIN`), and the address certbot registers the certificate under (required) |
| `NGINX_HARDEN` | setup | `1` restarts a dead nginx (a systemd drop-in) and uses `reload-or-restart` |
| `NGINX_SSL`, `NGINX_XFF` | setup | Replace certbot's two nginx include lines, and the `X-Forwarded-For` value (default `$remote_addr`, the address nginx saw; `$proxy_add_x_forwarded_for` appends to what the visitor sent) |
| `NGINX_GZIP` | setup | The gzip lines in the TLS server block: JS, CSS, JSON, SVG, XML and feeds, beside the HTML nginx.conf already compresses. `""` drops them, for a site that writes its own: nginx refuses a second `gzip_vary`, so a deploy.conf or hook with gzip lines of its own sets this to `""` or drops its lines when its pin moves |

The setup hook (`SETUP_HOOK`) may also define `before_stop`, `before_release` (the service is
stopped; setting `SKIP_ROTATE=1` keeps `deploy.prev` as it is), `after_install`, and
`write_tls_site` (a site of its own); `UNIT_AFTER`, `UNIT_UNIT_EXTRA` and `UNIT_SERVICE_EXTRA` add to
the unit.

The droplet decides the port: `PORT=<n>` in `/var/www/<domain>/.env`.

## Dry run

```
DRY_RUN=1 npm run deploy
```

Builds for real, then plays the droplet in a scratch directory (`DROPLET_ROOT`, a new temp directory
unless set). Every remote command is printed and written to `$DROPLET_ROOT/commands.log`; the unit
and nginx files it would write are left under that directory. Nothing leaves the machine. The
played droplet gets `PORT=3000` when the app ships no env file, only the `PORT` lines of one it
copies, and the names of one it pipes (an app whose deploy hook pipes it), each value set replaced by `played`. The
`GATE` runs for real; `SKIP_TESTS=1` skips it.

## Deploying with no downtime

`SWAP=1` in deploy.conf puts each release in slot `a` (port `PORT`) or `b` (`PORT + 1`) beside the one
serving, under the unit `<service>@<slot>`. It waits for `/api/health` to answer JSON whose own `ok` is
`true` and whose `info.build` names the build (a check's `ok` inside the answer does not count), runs
`SWAP_CHECK` in the release with `SLOT_URL` set, moves nginx to it through an upstream in
`/etc/nginx/conf.d/<domain>-upstream.conf`, and stops the old slot `SWAP_DRAIN` seconds later (2). Any
failure before that stops the new release and leaves the old one serving. `live` names the slot, `deploy`
links to it, and `rollback.sh` in the app's base directory puts the other slot back the same way.
`KEEP_ASSETS` names a directory whose last two weeks of files carry over, for a tab left open. A hook
writes `proxy_pass http://${PROXY_TO};`. An app without `SWAP` keeps its one unit and its restart.
