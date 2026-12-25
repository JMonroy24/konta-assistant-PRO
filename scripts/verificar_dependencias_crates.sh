#!/usr/bin/env bash
# Verifica las reglas de dependencia entre crates del workspace (AGENTS.md §1, tarea QA-001).
set -euo pipefail
cd "$(dirname "$0")/../backend/crates"

fallo=0

prohibir() {
  local crate=$1
  shift
  local archivo="$crate/Cargo.toml"
  for dep in "$@"; do
    if grep -qE "^[[:space:]]*${dep}[[:space:]]*=" "$archivo"; then
      echo "ERROR: $archivo no puede depender de '$dep'" >&2
      fallo=1
    fi
  done
}

prohibir domain application tax-engine infrastructure api
prohibir application tax-engine infrastructure api
prohibir tax-engine application infrastructure api
prohibir infrastructure api

if [ "$fallo" -ne 0 ]; then
  exit 1
fi
echo "OK: dependencias entre crates respetan la arquitectura."
