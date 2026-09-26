#!/bin/bash
# Build an aweft app into ./build.zip. Run from the app (npm run build); this repo is its
# app-deploy submodule and deploy.conf in the app root names what differs.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE/.."

BEFORE_VITE=()
AFTER_VITE=()
AFTER_SHIP=()
NVM_NODE=25
. ./deploy.conf

# The stack is a submodule of TypeScript source, and its packages point their exports at a compiled
# dist/ that a submodule checkout does not carry, so everything below asks for the source by name
# (aweft design 256). `.npmrc` does that for what npm runs; this line does it for the times this
# script is run straight from a shell, deploy.sh included, and for the bundler, which resolves its
# own config file before any setting inside that file can apply.
export NODE_OPTIONS="${NODE_OPTIONS:-} --conditions=aweft-source"

BUILD_DIR="./build"
ZIP_FILE="./build.zip"

# What this build is called: the commit it was built from and when. deploy.sh sets it so the zip it
# ships and the answer /api/health gives are one name; a bare build makes its own.
BUILD_ID="${BUILD_ID:-$(git rev-parse --short HEAD)-$(date -u +%Y%m%d%H%M%S)}"
export BUILD_ID   # vite.config.ts stamps the page with it, so a visit names the build it hit

rm -rf "$BUILD_DIR" ./dist
rm -f "$ZIP_FILE"

# A site that renders its aweft pin into the pages (links, footer) must be built from exactly that
# commit. A dirty submodule is a build that lies about its pin; ALLOW_DIRTY=1 is for a local build
# while a stack change is still on a branch.
if [[ "${REQUIRE_CLEAN_AWEFT:-}" == "1" && -n "$(git -C ./aweft status --porcelain)" && "${ALLOW_DIRTY:-}" != "1" ]]; then
	echo "the aweft submodule has uncommitted changes; the pages would claim a commit they are not. Commit them upstream and move the pin, or set ALLOW_DIRTY=1 for a local build." >&2
	exit 1
fi

for step in "${BEFORE_VITE[@]}"; do eval "$step"; done

# `--configLoader native` has Node import the config rather than the bundler pre-bundling it with
# a resolver of its own, which is the only way the condition above reaches the plugin the config
# imports.
NODE_ENV=production npx --no-install vite build --configLoader native

for step in "${AFTER_VITE[@]}"; do eval "$step"; done

# What ships is a trimmed copy of the app, laid out as it is here, so every relative path inside
# the server means on the droplet what it means locally. SHIP entries may be globs.
mkdir -p "$BUILD_DIR"
for pattern in "${SHIP[@]}"; do
	for path in $pattern; do
		cp -r --parents "$path" "$BUILD_DIR/"
	done
done

# The stamp the server reads beside itself and answers from /api/health, so a poll can tell this
# build from the one it replaced. A checkout has no such file and answers null.
printf '{ "build": "%s" }\n' "$BUILD_ID" > "$BUILD_DIR/build.json"

# The stack: source, manifests and the data files a package keeps beside its source (`text.json`).
# No tests, no recipes, no git history.
mkdir -p "$BUILD_DIR/aweft/packages"
cp ./aweft/package.json "$BUILD_DIR/aweft/package.json"
for pkg in ./aweft/packages/*/; do
	name="$(basename "$pkg")"
	mkdir -p "$BUILD_DIR/aweft/packages/$name"
	cp -r "$pkg/src" "$BUILD_DIR/aweft/packages/$name/src"
	cp "$pkg/package.json" "$BUILD_DIR/aweft/packages/$name/package.json"
	for extra in "$pkg"/*.json; do
		[[ "$(basename "$extra")" == "package.json" ]] || cp "$extra" "$BUILD_DIR/aweft/packages/$name/"
	done
done

# The deploy manifest: the same workspace links and runtime dependencies, none of the tooling. Or,
# with MANIFEST=full, the app's own package.json and lock, so the droplet installs what was tested.
if [[ "${MANIFEST:-}" == "full" ]]; then
	cp ./package.json "$BUILD_DIR/package.json"
	[[ ! -f ./package-lock.json ]] || cp ./package-lock.json "$BUILD_DIR/package-lock.json"
else
DOMAIN="$DOMAIN" node --input-type=module -e '
	import { readFileSync, writeFileSync } from "node:fs";
	const own = JSON.parse(readFileSync("./package.json", "utf8"));
	writeFileSync("./build/package.json", JSON.stringify({
		name: `${process.env.DOMAIN}-deploy`,
		private: true,
		type: "module",
		workspaces: own.workspaces,
		dependencies: own.dependencies,
	}, null, "\t") + "\n");
'
fi
cp ./.npmrc "$BUILD_DIR/.npmrc"

for step in "${AFTER_SHIP[@]}"; do eval "$step"; done

# run.sh passes the condition on the command line, because .npmrc reaches what npm runs and not a
# bare `node`. It installs the dependencies itself unless setup.sh does (SETUP_INSTALL). RUN_SH
# ships an app's own instead.
if [[ -n "${RUN_SH:-}" ]]; then
	cp "./$RUN_SH" "$BUILD_DIR/run.sh"
else
	{
		echo '#!/bin/bash'
		echo 'SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"'
		[[ -z "$NVM_NODE" ]] || printf '. ~/.nvm/nvm.sh\nnvm use %s\n' "$NVM_NODE"
		echo 'cd "$SCRIPT_DIR"'
		[[ -n "${SETUP_INSTALL:-}" ]] || echo 'npm i --omit=dev'
		echo "node --conditions=aweft-source --import @aweftjs/build/loader $ENTRY"
	} > "$BUILD_DIR/run.sh"
fi

# setup.sh runs on the droplet and reads deploy.conf, and the setup hook if the app has one, from
# beside it.
cp "$HERE/setup.sh" "$BUILD_DIR/setup.sh"
cp ./deploy.conf "$BUILD_DIR/deploy.conf"
[[ -z "${SETUP_HOOK:-}" ]] || cp "./$SETUP_HOOK" "$BUILD_DIR/$SETUP_HOOK"
chmod +x "$BUILD_DIR/run.sh" "$BUILD_DIR/setup.sh"

pushd "$BUILD_DIR" >/dev/null
zip -rq "../$ZIP_FILE" .
popd >/dev/null

du -sh "$BUILD_DIR"
du -sh "$ZIP_FILE"
echo "build $BUILD_ID"
