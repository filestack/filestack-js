#!/usr/bin/env bash
#
# Installs the packed filestack-js into an empty project (no other packages) and
# checks that Node can load it the way customers do: require(), import and
# getMimetype. Jest can't catch this, because it transforms file-type before running it.
#
#   npm run build && npm run test:smoke        # packs the current build
#   scripts/smoke-node.sh path/to/filestack-js-x.y.z.tgz
#
# Expected on every Node version: the SDK loads, and getMimetype detects from the file
# name. Where Node can require() ESM (20.19+, 22.12+) it also detects from content.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if [ $# -gt 0 ]; then
  TARBALL="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
else
  (cd "$ROOT" && npm pack --ignore-scripts --silent --pack-destination "$WORK" >/dev/null)
  TARBALL="$(ls "$WORK"/filestack-js-*.tgz)"
fi

cd "$WORK"
npm init -y >/dev/null
npm install --no-audit --no-fund --loglevel=error "$TARBALL" >/dev/null

echo "Node $(node -v), $(node -p "'filestack-js ' + require('filestack-js/package.json').version")"

cat > check.cjs <<'EOF'
const assert = require('assert');
const filestack = require('filestack-js');

assert.strictEqual(typeof filestack.init, 'function', 'require: init is not exported');
console.log('ok  require("filestack-js")');
EOF

cat > check.mjs <<'EOF'
import assert from 'node:assert';
import filestackDefault, { init, getMimetype } from 'filestack-js';

assert.strictEqual(typeof init, 'function', 'import: init is not exported');
assert.strictEqual(typeof filestackDefault.init, 'function', 'import: default export has no init');
console.log('ok  import "filestack-js"');

// 1x1 PNG
const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==', 'base64');
const canRequireEsm = Boolean(process.features.require_module);

assert.strictEqual(await getMimetype(png, 'photo.png'), 'image/png', 'getMimetype: wrong type from the file name');
console.log('ok  getMimetype(png, "photo.png") === "image/png"');

const expected = canRequireEsm ? 'image/png' : 'application/octet-stream';
assert.strictEqual(await getMimetype(png), expected, 'getMimetype: wrong type without a file name');
console.log(`ok  getMimetype(png) === "${expected}" (${canRequireEsm ? 'from content' : 'no require(esm) on this Node: name-based fallback'})`);
EOF

node check.cjs
node check.mjs
