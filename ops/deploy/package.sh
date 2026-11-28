#!/usr/bin/env bash
# Build the release tarball that ops/deploy/deploy.sh unpacks (Phase 8). Used by .github/workflows/deploy.yml and the rehearsal rig,
# so CI and a manual deploy produce the same layout.
#
#   ops/deploy/package.sh <out.tar.gz>        (run from anywhere; the SPA must already be built: cd web && npm run build)
#
# Layout:  api/ (no vendor, tests, .env or runtime storage; composer runs on the server)   web/ (the contents of web/dist)   ops/
# Rig-only extras (never used in a real deploy): PACKAGE_EXTRA_MIGRATIONS=<dir> adds migration files, PACKAGE_MARKER=<text> writes api/RELEASE_MARKER.
set -euo pipefail
out="${1:?usage: package.sh <out.tar.gz>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[ -f "$ROOT/web/dist/index.html" ] || { echo "ERROR: web/dist is missing: build the SPA first (cd web && npm run build)" >&2; exit 1; }

pkg="$(mktemp -d)"; trap 'rm -rf "$pkg"' EXIT
mkdir -p "$pkg/api" "$pkg/web" "$pkg/ops"
# Anchored (./vendor, not vendor): resources/views/vendor/mail holds the project's own mail templates and must ship.
tar -C "$ROOT/api" --exclude=./vendor --exclude=./tests --exclude=./.env --exclude='./.env.*' --exclude=./node_modules \
    --exclude='./storage/logs/*' --exclude='./storage/framework/*' --exclude='./storage/app/private/*' --exclude='./bootstrap/cache/*.php' \
    -cf - . | tar -C "$pkg/api" -xf -
cp -a "$ROOT/web/dist/." "$pkg/web/"
cp -a "$ROOT/ops/." "$pkg/ops/"
[ -z "${PACKAGE_EXTRA_MIGRATIONS:-}" ] || cp -a "$PACKAGE_EXTRA_MIGRATIONS"/. "$pkg/api/database/migrations/"
[ -z "${PACKAGE_MARKER:-}" ] || echo "$PACKAGE_MARKER" > "$pkg/api/RELEASE_MARKER"
mkdir -p "$(dirname "$out")"
tar -C "$pkg" -czf "$out" api web ops
echo "wrote $out ($(du -h "$out" | cut -f1))"
