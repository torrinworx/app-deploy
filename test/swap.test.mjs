// SWAP=1 played on a scratch droplet through dry-run/: the new release goes up beside the old one and
// nothing the visitor reaches moves until it has passed.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, lstatSync, mkdtempSync, mkdirSync, readFileSync, readlinkSync, utimesSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '..');

const droplet = () => {
	const scratch = mkdtempSync(join(tmpdir(), 'app-deploy-swap-'));
	const root = join(scratch, 'root');
	for (const dir of ['etc/systemd/system', 'etc/nginx/sites-available', 'etc/nginx/sites-enabled', 'etc/nginx/conf.d', 'etc/letsencrypt/live/site.test', 'var/www/site.test/deploy/dist/assets']) {
		mkdirSync(join(root, dir), { recursive: true });
	}
	writeFileSync(join(root, 'var/www/site.test/.env'), 'PORT=3999\n');
	writeFileSync(join(root, 'var/www/site.test/deploy/old'), 'the release serving now');
	writeFileSync(join(root, 'var/www/site.test/deploy/run.sh'), '#!/usr/bin/env bash\n', { mode: 0o755 });
	writeFileSync(join(root, 'etc/systemd/system/site.test.service'), '[Unit]\n');
	writeFileSync(join(root, 'var/www/site.test/deploy/dist/assets/old.js'), 'old');
	for (const pem of ['fullchain.pem', 'privkey.pem']) writeFileSync(join(root, 'etc/letsencrypt/live/site.test', pem), '');
	return { scratch, root, log: join(scratch, 'commands.log') };
};

const deploy = ({ scratch, root, log }, name, { extra = '', env = {}, hook = '' } = {}) => {
	const build = join(scratch, name);
	mkdirSync(join(build, 'dist/assets'), { recursive: true });
	writeFileSync(join(build, 'deploy.conf'), `DOMAIN=site.test\nEMAIL=certs@site.test\nPORT=3999\nSTATS_LOG=site.stats.log\nENTRY=main.js\nNVM_NODE=\nSWAP=1\nSWAP_DRAIN=0\nSWAP_WAIT=2\nKEEP_ASSETS=dist/assets\n${extra}\n`);
	if (hook) { writeFileSync(join(build, 'hook.sh'), hook); writeFileSync(join(build, 'deploy.conf'), 'SETUP_HOOK=hook.sh\n', { flag: 'a' }); }
	writeFileSync(join(build, 'run.sh'), '#!/usr/bin/env bash\n');
	writeFileSync(join(build, 'package.json'), '{}');
	writeFileSync(join(build, 'dist/assets', `${name}.js`), name);
	return spawnSync('bash', [join(repo, 'setup.sh'), build], {
		encoding: 'utf8',
		timeout: 60_000,
		env: {
			...process.env, ...env,
			BUILD_ID: name,
			DROPLET_ROOT: root,
			DRY_RUN_LOG: log,
			PATH: `${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`,
			HOME: join(repo, 'dry-run/on-droplet/home'),
		},
	});
};

const base = (root, file) => join(root, 'var/www/site.test', file);
const upstream = (root) => readFileSync(join(root, 'etc/nginx/conf.d/site.test-upstream.conf'), 'utf8');
const commands = (log) => readFileSync(log, 'utf8').split('\n');
const at = (lines, part) => lines.findLastIndex((line) => line.endsWith(part));

test('the first swap starts beside the plain unit, moves nginx, and only then stops it', () => {
	const play = droplet();
	const run = deploy(play, 'one');
	assert.equal(run.status, 0, run.stderr.slice(-1500));
	const lines = commands(play.log);
	const started = at(lines, 'systemctl start site.test@b');
	const health = lines.findLastIndex((line) => line.includes('127.0.0.1:4000/api/health'));
	const stopped = at(lines, 'systemctl stop site.test');
	const reload = lines.findIndex((line, index) => index > health && line.includes('systemctl reload nginx'));
	assert.ok(started >= 0 && started < health && health < reload && reload < stopped, lines.join('\n'));
	assert.ok(!lines.slice(0, started).some((line) => /systemctl stop site\.test$/.test(line)), 'nothing stopped before the new one started');
	assert.match(upstream(play.root), /server 127\.0\.0\.1:4000;/);
	assert.match(readFileSync(join(play.root, 'etc/nginx/sites-available/site.test'), 'utf8'), /proxy_pass http:\/\/site_test_app;/);
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'b');
	assert.ok(lstatSync(base(play.root, 'deploy')).isSymbolicLink());
	assert.equal(readlinkSync(base(play.root, 'deploy')), 'b');
	assert.ok(existsSync(base(play.root, 'a/old')), 'the old release becomes slot a, for a rollback');
	assert.ok(!existsSync(join(play.root, 'etc/systemd/system/site.test.service')), 'the plain unit is gone');
	assert.ok(existsSync(join(play.root, 'etc/systemd/system/site.test@.service')));
	assert.equal(readFileSync(base(play.root, 'b.env'), 'utf8').trim(), 'PORT=4000');
	assert.equal(readFileSync(base(play.root, 'a.env'), 'utf8').trim(), 'PORT=3999');
	rmSync(play.scratch, { recursive: true, force: true });
});

test('slots take turns, and the last build\'s files stay for open tabs', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	writeFileSync(play.log, '');
	const second = deploy(play, 'two');
	assert.equal(second.status, 0, second.stderr.slice(-1500));
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'a');
	assert.match(upstream(play.root), /127\.0\.0\.1:3999/);
	const lines = commands(play.log);
	assert.ok(at(lines, 'systemctl start site.test@a') < at(lines, 'systemctl stop site.test@b'));
	assert.ok(existsSync(base(play.root, 'a/dist/assets/two.js')));
	assert.ok(existsSync(base(play.root, 'a/dist/assets/one.js')), 'the build before it');
	assert.ok(existsSync(base(play.root, 'b/run.sh')), 'the slot it replaced stays, stopped, for a rollback');
	rmSync(play.scratch, { recursive: true, force: true });
});

test('the release leaving keeps its files however old they are, and what it only carried goes after two weeks', () => {
	const play = droplet();
	const long = new Date(Date.now() - 20 * 86_400_000);
	utimesSync(base(play.root, 'deploy/dist/assets/old.js'), long, long);
	assert.equal(deploy(play, 'one').status, 0);
	assert.ok(existsSync(base(play.root, 'b/dist/assets/old.js')), 'a release built long ago served until this minute');
	utimesSync(base(play.root, 'b/dist/assets/old.js'), long, long);
	const built = base(play.root, 'b/dist/assets/one.js');
	utimesSync(built, long, long);
	assert.equal(deploy(play, 'two').status, 0);
	assert.ok(!existsSync(base(play.root, 'a/dist/assets/old.js')), 'carried, and old');
	assert.ok(existsSync(base(play.root, 'a/dist/assets/one.js')), 'its own');
	rmSync(play.scratch, { recursive: true, force: true });
});

const refused = (run, play) => {
	assert.notEqual(run.status, 0);
	const lines = commands(play.log);
	assert.ok(at(lines, 'systemctl stop site.test@a') > at(lines, 'systemctl start site.test@a'), lines.join('\n'));
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'b', 'the live slot did not change');
	assert.equal(readlinkSync(base(play.root, 'deploy')), 'b');
	assert.match(upstream(play.root), /127\.0\.0\.1:4000/, 'nginx stays on the old release');
	assert.ok(!lines.some((line) => line.includes('systemctl stop site.test@b')), 'the old release was never stopped');
	assert.ok(at(lines, 'systemctl reload nginx') > at(lines, 'systemctl start site.test@a'), 'nginx goes back too');
	assert.ok(!existsSync(base(play.root, 'a')), 'a refused release is gone, so no rollback can put it live');
};

test('a failed smoke check ends the deploy with the old release serving', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	writeFileSync(play.log, '');
	refused(deploy(play, 'two', { extra: 'SWAP_CHECK=\'[[ "$SLOT_URL" == nothing ]]\'' }), play);
	rmSync(play.scratch, { recursive: true, force: true });
});

test('the check is given the new release\'s own address, and runs in its directory', () => {
	const play = droplet();
	const run = deploy(play, 'one', { extra: 'SWAP_CHECK=\'echo "$SLOT_URL $(ls run.sh)" > checked\'' });
	assert.equal(run.status, 0, run.stderr.slice(-1500));
	assert.equal(readFileSync(base(play.root, 'b/checked'), 'utf8').trim(), 'http://127.0.0.1:4000 run.sh');
	rmSync(play.scratch, { recursive: true, force: true });
});

test('a release that never answers ends the deploy with the old release serving', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	writeFileSync(play.log, '');
	refused(deploy(play, 'two', { env: { DRY_RUN_HEALTH_FAIL: '1' } }), play);
	rmSync(play.scratch, { recursive: true, force: true });
});

test('a health answer for another build is not this release', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	writeFileSync(play.log, '');
	const script = join(play.scratch, 'fake');
	mkdirSync(script);
	writeFileSync(join(script, 'curl'), '#!/usr/bin/env bash\nprintf \'{"ok":true,"info":{"build":"someone-else"}}\'\n', { mode: 0o755 });
	const run = spawnSync('bash', ['-c', `PATH=${script}:$PATH bash "$0" "$1"`, join(repo, 'setup.sh'), (() => {
		const build = join(play.scratch, 'two');
		mkdirSync(build);
		writeFileSync(join(build, 'deploy.conf'), 'DOMAIN=site.test\nEMAIL=certs@site.test\nPORT=3999\nSTATS_LOG=s\nENTRY=m\nNVM_NODE=\nSWAP=1\nSWAP_DRAIN=0\nSWAP_WAIT=1\n');
		writeFileSync(join(build, 'run.sh'), '');
		return build;
	})()], { encoding: 'utf8', env: { ...process.env, BUILD_ID: 'two', DROPLET_ROOT: play.root, DRY_RUN_LOG: play.log, PATH: `${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`, HOME: join(repo, 'dry-run/on-droplet/home') } });
	assert.notEqual(run.status, 0);
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'b');
	rmSync(play.scratch, { recursive: true, force: true });
});

// A setup run whose curl answers `body` for every health ask, as a release that started but is broken
// would. Built from the same pieces as the test above.
const answering = (play, name, body) => {
	const fake = join(play.scratch, `fake-${name}`);
	mkdirSync(fake);
	writeFileSync(join(fake, 'curl'), `#!/usr/bin/env bash\nprintf '%s' '${body}'\n`, { mode: 0o755 });
	const build = join(play.scratch, name);
	mkdirSync(build);
	writeFileSync(join(build, 'deploy.conf'), 'DOMAIN=site.test\nEMAIL=certs@site.test\nPORT=3999\nSTATS_LOG=s\nENTRY=m\nNVM_NODE=\nSWAP=1\nSWAP_DRAIN=0\nSWAP_WAIT=1\n');
	writeFileSync(join(build, 'run.sh'), '');
	return spawnSync('bash', ['-c', `PATH=${fake}:$PATH bash "$0" "$1"`, join(repo, 'setup.sh'), build], { encoding: 'utf8', env: { ...process.env, BUILD_ID: name, DROPLET_ROOT: play.root, DRY_RUN_LOG: play.log, PATH: `${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`, HOME: join(repo, 'dry-run/on-droplet/home') } });
};

test('a release that says it is not ok is not this release, whatever a check inside its answer says', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	const run = answering(play, 'two', '{"ok":false,"info":{"build":"two"},"checks":{"backup":{"ok":true}}}');
	assert.notEqual(run.status, 0);
	assert.match(run.stderr, /never answered/);
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'b');
	rmSync(play.scratch, { recursive: true, force: true });
});

test('a build named anywhere but info.build is not this release', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	const run = answering(play, 'two', '{"ok":true,"info":{"build":"one"},"note":"two"}');
	assert.notEqual(run.status, 0);
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'b');
	rmSync(play.scratch, { recursive: true, force: true });
});

const rollback = (play, env = {}) => {
	const script = readFileSync(base(play.root, 'rollback.sh'), 'utf8').replaceAll('/var/www/', `${play.root}/var/www/`).replaceAll('/etc/nginx/', `${play.root}/etc/nginx/`);
	return spawnSync('bash', ['-c', script], { encoding: 'utf8', timeout: 30_000, env: { ...process.env, ...env, DROPLET_ROOT: play.root, DRY_RUN_LOG: play.log, PATH: `${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`, HOME: join(repo, 'dry-run/on-droplet/home') } });
};

test('rollback.sh starts the other slot, moves nginx once it answers, then stops this one', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	writeFileSync(play.log, '');
	const run = rollback(play);
	assert.equal(run.status, 0, run.stderr.slice(-1500));
	const lines = commands(play.log);
	assert.ok(at(lines, 'systemctl start site.test@a') < at(lines, 'systemctl reload nginx'));
	assert.ok(at(lines, 'systemctl reload nginx') < at(lines, 'systemctl stop site.test@b'), lines.join('\n'));
	assert.ok(at(lines, 'systemctl enable site.test@a') >= 0);
	assert.match(upstream(play.root), /upstream site_test_app \{\n {4}server 127\.0\.0\.1:3999;\n\}\n/);
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'a');
	assert.equal(readlinkSync(base(play.root, 'deploy')), 'a');
	rmSync(play.scratch, { recursive: true, force: true });
});

test('rollback.sh does not move to a slot that says it is not ok, whatever a check inside its answer says', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	const fake = join(play.scratch, 'fake-rollback');
	mkdirSync(fake);
	writeFileSync(join(fake, 'curl'), `#!/usr/bin/env bash\nprintf '%s' '{"ok":false,"checks":{"backup":{"ok":true}}}'\n`, { mode: 0o755 });
	const script = readFileSync(base(play.root, 'rollback.sh'), 'utf8').replaceAll('/var/www/', `${play.root}/var/www/`).replaceAll('/etc/nginx/', `${play.root}/etc/nginx/`).replace('seq 1 45', 'seq 1 1');
	const run = spawnSync('bash', ['-c', script], { encoding: 'utf8', timeout: 30_000, env: { ...process.env, DROPLET_ROOT: play.root, DRY_RUN_LOG: play.log, PATH: `${fake}:${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`, HOME: join(repo, 'dry-run/on-droplet/home') } });
	assert.notEqual(run.status, 0);
	assert.match(run.stderr, /never answered/);
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'b');
	rmSync(play.scratch, { recursive: true, force: true });
});

test('rollback.sh after a refused deploy has nothing to put back, and leaves the live release', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	assert.equal(deploy(play, 'two').status, 0);
	assert.notEqual(deploy(play, 'bad', { extra: "SWAP_CHECK='false'" }).status, 0);
	const run = rollback(play);
	assert.notEqual(run.status, 0);
	assert.match(run.stderr, /no release in slot b/);
	assert.equal(readFileSync(base(play.root, 'live'), 'utf8').trim(), 'a');
	rmSync(play.scratch, { recursive: true, force: true });
});

test('a slot left running by a deploy that died is stopped first, and the swap names the slot before it stops the old one', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	writeFileSync(play.log, '');
	assert.equal(deploy(play, 'two').status, 0);
	const lines = commands(play.log);
	const stale = lines.findIndex((line) => line.includes('systemctl stop site.test@a'));
	assert.ok(stale >= 0 && stale < lines.findIndex((line) => line.endsWith('systemctl start site.test@a')));
	assert.ok(at(lines, 'systemctl enable site.test@a') >= 0);
	rmSync(play.scratch, { recursive: true, force: true });
});

test('the unit reads its slot\'s port after the site\'s env file, so the slot wins', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	const unit = readFileSync(join(play.root, 'etc/systemd/system/site.test@.service'), 'utf8');
	assert.ok(unit.indexOf('EnvironmentFile=/var/www/site.test/.env') < unit.indexOf('EnvironmentFile=/var/www/site.test/%i.env'));
	rmSync(play.scratch, { recursive: true, force: true });
});

test('a failure after nginx was pointed at the new release puts it back', () => {
	const play = droplet();
	assert.equal(deploy(play, 'one').status, 0);
	writeFileSync(play.log, '');
	const run = deploy(play, 'two', { hook: 'after_service() { [[ "$(cat "$R$UPSTREAM_FILE")" == *:3999* ]] || exit 9; exit 3; }\n' });
	assert.equal(run.status, 3, run.stderr.slice(-800));
	refused(run, play);
	rmSync(play.scratch, { recursive: true, force: true });
});

test('a site with no SWAP keeps the plain unit and its restart', () => {
	const scratch = mkdtempSync(join(tmpdir(), 'app-deploy-plain-'));
	const root = join(scratch, 'root');
	const build = join(scratch, 'build');
	for (const dir of ['etc/systemd/system', 'etc/nginx/sites-available', 'etc/nginx/sites-enabled', 'etc/letsencrypt/live/site.test', 'var/www/site.test']) mkdirSync(join(root, dir), { recursive: true });
	mkdirSync(build);
	writeFileSync(join(build, 'deploy.conf'), 'DOMAIN=site.test\nEMAIL=certs@site.test\nPORT=3999\nSTATS_LOG=site.stats.log\nENTRY=main.js\nNVM_NODE=\n');
	writeFileSync(join(build, 'run.sh'), '');
	writeFileSync(join(root, 'var/www/site.test/.env'), 'PORT=3999\n');
	for (const pem of ['fullchain.pem', 'privkey.pem']) writeFileSync(join(root, 'etc/letsencrypt/live/site.test', pem), '');
	const run = spawnSync('bash', [join(repo, 'setup.sh'), build], { encoding: 'utf8', env: { ...process.env, DROPLET_ROOT: root, DRY_RUN_LOG: join(scratch, 'log'), PATH: `${join(repo, 'dry-run/on-droplet')}:${join(repo, 'dry-run')}:${process.env.PATH}`, HOME: join(repo, 'dry-run/on-droplet/home') } });
	assert.equal(run.status, 0, run.stderr.slice(-1500));
	assert.match(readFileSync(join(root, 'etc/nginx/sites-available/site.test'), 'utf8'), /proxy_pass http:\/\/127\.0\.0\.1:3999;/);
	assert.ok(existsSync(join(root, 'etc/systemd/system/site.test.service')));
	assert.ok(readFileSync(join(scratch, 'log'), 'utf8').includes('systemctl restart site.test'));
	rmSync(scratch, { recursive: true, force: true });
});
