#!/usr/bin/env bash
# Dependency audit (ADR-001 / CONTEXT rule 1): fail if any Package.swift or
# project.yml references a remote dependency URL. Local `path:` packages and
# Apple frameworks only. See docs/dependency-audit.md.
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
status=0

files=$(find "$ROOT" \
  \( -name .git -o -name DerivedData -o -name build -o -name .build \
     -o -name '*.xcodeproj' -o -name .swiftpm \) -prune -o \
  \( -name 'Package.swift' -o -name 'project.yml' \) -print)

if [ -z "$files" ]; then
  echo "audit-deps: no manifests found under $ROOT" >&2
  exit 2
fi

while IFS= read -r f; do
  rel="${f#"$ROOT"/}"
  # Remote URLs (http(s)://, git@ ssh remotes) or SPM/XcodeGen 'url:' dep keys.
  matches=$(grep -nE 'https?://|url:|\.git["'\'' ]|git@' "$f" | grep -vE '^[0-9]+: *#' || true)
  if [ -n "$matches" ]; then
    echo "VIOLATION: remote dependency reference in ${rel}:"
    echo "$matches"
    status=1
  fi
done <<< "$files"

if [ "$status" -eq 0 ]; then
  echo "audit-deps: OK — no remote dependencies in $(echo "$files" | wc -l | tr -d ' ') manifest(s)"
fi
exit "$status"
