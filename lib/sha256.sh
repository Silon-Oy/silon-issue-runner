#!/usr/bin/env bash
# lib/sha256.sh — the package's one stdin → sha256 hex helper (shasum on macOS,
# sha256sum elsewhere). Function-only, idempotent to source.
#
# Consumers: lib/finding-issues.sh (finding fingerprint), lib/epic.sh (epic
# review child-set fingerprint), status-digest.sh (digest fingerprint).
# lib/claude-profiles.sh keeps its own variant on purpose: it must yield nothing
# (not fail) when neither tool exists.

# sha256_hex — sha256 hex digest of stdin, one line.
sha256_hex() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'
  else sha256sum | awk '{print $1}'; fi
}
