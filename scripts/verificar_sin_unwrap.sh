#!/usr/bin/env bash
# Falla si hay unwrap() o expect( fuera de código de prueba (AGENTS.md §4, tarea BAS-003).
# Se excluyen: tests.rs, *_tests.rs, testing.rs (dobles de prueba) y todo lo que sigue a
# una línea "#[cfg(test)]" cuando la línea siguiente declara un módulo ("mod ...").
set -euo pipefail
cd "$(dirname "$0")/../backend/crates"
fallo=0
while IFS= read -r archivo; do
  salida=$(awk -v F="$archivo" '
    pendiente==1 { if ($0 ~ /^[[:space:]]*mod[[:space:]]+[A-Za-z_]/) { exit } pendiente=0 }
    /^[[:space:]]*#\[cfg\(test\)\][[:space:]]*$/ { pendiente=1; next }
    /unwrap\(\)|\.expect\(/ { print F ":" NR ": " $0 }
  ' "$archivo")
  if [ -n "$salida" ]; then echo "$salida"; fallo=1; fi
done < <(find . -path '*/src/*.rs' ! -name tests.rs ! -name '*_tests.rs' ! -name testing.rs | sort)
if [ "$fallo" -ne 0 ]; then echo "ERROR: unwrap()/expect( fuera de pruebas (ver líneas arriba)." >&2; exit 1; fi
echo "OK: sin unwrap()/expect( fuera de pruebas."
