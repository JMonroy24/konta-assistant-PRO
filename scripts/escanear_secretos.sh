#!/usr/bin/env bash
# Escaneo de secretos en los archivos versionados (tareas BAS-004 y QA-001).
# Falla (código 1) si encuentra claves privadas, claves AWS, la contraseña por defecto histórica
# o asignaciones con un valor literal a variables de contraseña/secreto/token.
# Limitación declarada: la regla de asignaciones no revisa archivos .rs (las pruebas de Rust usan
# valores ficticios); las reglas de clave privada, AWS y contraseña histórica sí revisan todo.
set -euo pipefail
cd "$(dirname "$0")/.."

patron_clave_privada='BEGIN [A-Z ]*PRIVATE KEY'
patron_aws='AKIA[0-9A-Z]{16}'
patron_historico='adminsecretpassword'
patron_credencial="(PASSWORD|PASSWD|SECRET|TOKEN|API_KEY|JWT_CLAVES|PRIVATE_KEY)[A-Za-z_]*[[:space:]]*[:=][[:space:]]*['\"]?[A-Za-z0-9_./+-]{4,}"

# Valores permitidos solo para la regla de asignaciones: marcadores, referencias a variables
# y la credencial descartable del CI. Las demás reglas no admiten excepciones.
permitidos="CAMBIAR_ESTO|ci_postgres_password|\\\$\\{|os\\.environ|PASSWORD :'app_password'"
ninguno='^$' # no excluye ninguna línea con contenido

hallazgos=0

revisar() {
  local descripcion=$1 patron=$2 excepciones=$3
  shift 3
  local salida
  salida=$(git grep -nIE "$patron" -- . ':!scripts/escanear_secretos.sh' ':!*.lock' "$@" | grep -vE "$excepciones" || true)
  if [ -n "$salida" ]; then
    echo "[$descripcion]"
    echo "$salida"
    hallazgos=1
  fi
}

revisar "clave privada" "$patron_clave_privada" "$ninguno"
revisar "clave AWS" "$patron_aws" "$ninguno"
revisar "contraseña por defecto histórica" "$patron_historico" "$ninguno"
revisar "credencial literal" "$patron_credencial" "$permitidos" ':!*.rs'

if [ "$hallazgos" -ne 0 ]; then
  echo "ERROR: se encontraron posibles secretos (ver arriba)." >&2
  exit 1
fi
echo "OK: sin secretos en los archivos versionados."
