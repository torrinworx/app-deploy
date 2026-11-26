// SITE_USER played on a scratch droplet through dry-run/: the unit and its nightly jobs run as the
// site's own user, which writes only what SITE_WRITABLE names.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readdirSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '..');

/** Run setup.sh once for a site whose deploy.conf adds `extra`, and answer what it left behind. */
const setup = (extra) => {
	const scratch = mkdtempSync(join(tmpdir(), 'app-deploy-user-'));
	const root = join(scratch, 'root');
	const build = join(scratch, 'build');
	for (const dir of ['etc/systemd/system', 'etc/nginx/sites-available', 'etc/nginx/sites-enabled', 'etc/letsencrypt/live/site.test', 'var/www/site.test']) mkdirSync(join(root, dir), { recursive: true });
	mkdirSync(build);
	writeFileSync(join(build, 'deploy.conf'), `DOMAIN=site.test\nEMAIL=certs@site.test\nSTATS_LOG=site.stats.log\nENTRY=main.js\n${extra}\n`);
	writeFileSync(join(build, 'run.sh'), '');
	writeFileSync(join(root, 'var/www/site.test/.env'), 'PORT=3999\n');
	for (const pem of ['fullchain.pem', 'privkey.pem']) writeFileSync(join(root, 'etc/letsencrypt/live/site.test', pem), '');
	const log = join(scratch, 'log');
	writeFileSync(log, '');
	const run = spawnSync('bash', [join(repo, 'setup.sh'), build], {
		encoding: 'utf8',
		timeout: 60_000,
		env: { ...process.env, DROPLET_ROOT: root, DRY_RUN_LOG: log, PATH: `${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`, HOME: join(repo, 'dry-run/on-droplet/home') },
	});
	const units = Object.fromEntries(readdirSync(join(root, 'etc/systemd/system')).map((name) => [name, readFileSync(join(root, 'etc/systemd/system', name), 'utf8')]));
	const done = { run, read: (name) => units[name], commands: readFileSync(log, 'utf8').split('\n') };
	rmSync(scratch, { recursive: true, force: true });
	return done;
};

const lines = (unit) => unit.split('\n').map((line) => line.trim());

test('with SITE_USER the unit runs as that user, hardened, writing only SITE_WRITABLE', () => {
	const scratch = setup('NVM_NODE=""\nSETUP_INSTALL=true\nSITE_USER=site\nSITE_WRITABLE=(/var/lib/site /var/www/site.test/state)');
	assert.equal(scratch.run.status, 0, scratch.run.stderr.slice(-1500));
	const unit = lines(scratch.read('site.test.service'));
	for (const line of ['User=site', 'Group=site', 'NoNewPrivileges=yes', 'ProtectSystem=strict', 'ProtectHome=yes', 'PrivateTmp=yes', 'ReadWritePaths=/var/lib/site /var/www/site.test/state']) {
		assert.ok(unit.includes(line), `the unit says ${line}`);
	}
	assert.ok(scratch.commands.some((line) => line.startsWith('useradd --system') && line.endsWith(' site')), 'the user is made when it is missing');
	assert.ok(scratch.commands.includes('chown -RH site:site /var/www/site.test/state'), 'a writable path is the user\'s, through a link');
	assert.ok(!scratch.commands.some((line) => line.startsWith('chown') && line.includes('/var/www/site.test/deploy')), 'the release stays root\'s');
});

test('a nightly job runs as the site user too, on the droplet\'s own node wherever it is', () => {
	const scratch = setup('NVM_NODE=""\nSETUP_INSTALL=true\nSITE_USER=site\nBACKUPS=("backup|backup.mjs|04:30:00|Nightly copy|Nightly timer|network-online.target|network-online.target|")');
	assert.equal(scratch.run.status, 0, scratch.run.stderr.slice(-1500));
	const job = lines(scratch.read('site.test-backup.service'));
	assert.ok(job.includes('User=site'));
	assert.ok(job.includes('ProtectSystem=strict'));
	// The node first on the PATH, which in a dry run is the droplet's stand-in: a provisioned droplet
	// has node in /usr/local/bin and none in /usr/bin.
	assert.ok(job.includes(`ExecStart=${join(repo, 'dry-run/on-droplet/node')} /var/www/site.test/deploy/scripts/backup.mjs`), job.find((line) => line.startsWith('ExecStart')));
});

for (const [label, extra, said] of [
	['with no SETUP_INSTALL', 'NVM_NODE=""\nSITE_USER=site', /SITE_USER needs SETUP_INSTALL/],
	['with a writable path holding a space', 'NVM_NODE=""\nSETUP_INSTALL=true\nSITE_USER=site\nSITE_WRITABLE=("/var/lib/my site")', /SITE_WRITABLE entry \[\/var\/lib\/my site\]/],
	['with an empty writable entry', 'NVM_NODE=""\nSETUP_INSTALL=true\nSITE_USER=site\nSITE_WRITABLE=("")', /SITE_WRITABLE entry \[\]/],
	['with a relative writable path', 'NVM_NODE=""\nSETUP_INSTALL=true\nSITE_USER=site\nSITE_WRITABLE=(state)', /SITE_WRITABLE entry \[state\]/],
]) {
	test(`SITE_USER ${label} is refused before anything stops`, () => {
		const scratch = setup(extra);
		assert.equal(scratch.run.status, 1);
		assert.match(scratch.run.stderr, said);
		assert.ok(!scratch.commands.some((line) => line.startsWith('useradd') || line.startsWith('chown') || line.startsWith('systemctl stop')), 'the site was not stopped');
	});
}

test('SITE_USER with root\'s nvm is refused before anything is written', () => {
	const scratch = setup('NVM_NODE=25\nSETUP_INSTALL=true\nSITE_USER=site');
	assert.equal(scratch.run.status, 1);
	assert.match(scratch.run.stderr, /SITE_USER needs NVM_NODE=""/);
	assert.ok(!scratch.commands.some((line) => line.startsWith('useradd') || line.startsWith('systemctl stop')), 'the site was not stopped');
});

test('a site with no SITE_USER keeps a unit with no user, as before', () => {
	const scratch = setup('NVM_NODE=""');
	assert.equal(scratch.run.status, 0, scratch.run.stderr.slice(-1500));
	const unit = scratch.read('site.test.service');
	assert.doesNotMatch(unit, /^User=/m);
	assert.doesNotMatch(unit, /ProtectSystem/);
});
