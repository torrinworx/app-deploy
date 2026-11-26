// The nginx site setup.sh writes, played on a scratch droplet through dry-run/. Fast, unlike the
// No app is built, the build directory is a deploy.conf and an empty run.sh.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '..');

/** Run setup.sh for a site whose deploy.conf adds `extra`, and answer the TLS site it wrote. */
const siteFor = (extra) => {
	const scratch = mkdtempSync(join(tmpdir(), 'app-deploy-site-'));
	const root = join(scratch, 'root');
	const build = join(scratch, 'build');
	for (const dir of ['etc/systemd/system', 'etc/nginx/sites-available', 'etc/nginx/sites-enabled', 'etc/letsencrypt/live/site.test', 'tmp', 'var/www/site.test']) {
		mkdirSync(join(root, dir), { recursive: true });
	}
	mkdirSync(build);
	writeFileSync(join(build, 'deploy.conf'), `DOMAIN=site.test\nEMAIL=certs@site.test\nPORT=3999\nSTATS_LOG=site.stats.log\nENTRY=main.js\n${extra}\n`);
	writeFileSync(join(build, 'run.sh'), '#!/usr/bin/env bash\n');
	writeFileSync(join(build, 'package.json'), '{}');
	writeFileSync(join(root, 'var/www/site.test/.env'), 'PORT=3999\n');
	// A certificate already there, so setup.sh writes the TLS site rather than asking certbot.
	for (const pem of ['fullchain.pem', 'privkey.pem']) writeFileSync(join(root, 'etc/letsencrypt/live/site.test', pem), '');
	const run = spawnSync('bash', [join(repo, 'setup.sh'), build], {
		encoding: 'utf8',
		timeout: 60_000,
		env: {
			...process.env,
			DROPLET_ROOT: root,
			DRY_RUN_LOG: join(scratch, 'commands.log'),
			PATH: `${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`,
			HOME: join(repo, 'dry-run/on-droplet/home'),
		},
	});
	assert.equal(run.status, 0, `setup.sh failed: ${run.stderr.slice(-2000)}`);
	const site = readFileSync(join(root, 'etc/nginx/sites-available/site.test'), 'utf8');
	rmSync(scratch, { recursive: true, force: true });
	return site;
};

/** The 443 server block alone, where the gzip lines belong. */
const tlsBlock = (site) => site.slice(site.indexOf('listen 443'), site.indexOf('listen 80'));

const count = (text, line) => text.split('\n').filter((held) => held.trim().startsWith(line)).length;

test('the TLS site gzips JS, CSS, data and feeds, once, beside the HTML nginx.conf already does', () => {
	const tls = tlsBlock(siteFor(''));
	assert.equal(count(tls, 'gzip_vary on;'), 1, 'nginx refuses a second gzip_vary in one block');
	assert.equal(count(tls, 'gzip_types '), 1);
	const types = tls.split('\n').find((held) => held.trim().startsWith('gzip_types ')).trim().replace(/;$/, '').split(/\s+/).slice(1);
	for (const type of ['application/javascript', 'text/javascript', 'text/css', 'application/json', 'image/svg+xml', 'application/rss+xml', 'application/atom+xml']) {
		assert.ok(types.includes(type), `${type} is compressed`);
	}
	assert.ok(!types.includes('text/html'), 'text/html is always compressed, and naming it again makes nginx warn');
});

test('NGINX_GZIP="" in deploy.conf leaves the site with no gzip lines, for a site that writes its own', () => {
	const tls = tlsBlock(siteFor('NGINX_GZIP=""'));
	assert.equal(count(tls, 'gzip_'), 0);
});
