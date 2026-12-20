# AGENTS.md — Guía de ingeniería de Konta Assistant

Este documento define las reglas obligatorias para contribuir a **Konta Assistant**.

## 1. Reglas de dependencia entre crates

La arquitectura es hexagonal dentro de un monolito modular en Rust (`backend/crates/`):

| Crate | Puede depender de | Prohibido depender de |
| :--- | :--- | :--- |
| `domain` | Solo bibliotecas externas de tipos | Cualquier crate interno |
| `application` | `domain` | `tax-engine`, `infrastructure`, `api`, bases de datos |
| `tax-engine` | `domain` | `application`, `infrastructure`, `api` |
| `infrastructure` | `domain`, `application`, `tax-engine` | `api` |
| `api` y `worker` | `domain`, `application`, `infrastructure` | `tax-engine` directamente |

Dentro de `application`, los módulos se comunican mediante puertos o casos de uso, no accediendo a implementaciones concretas.

## 2. Reglas de base de datos PostgreSQL 16 (`konta_schema_completo.sql`)

- **Aislamiento multiempresa (RLS):** Toda operación de negocio debe ejecutarse dentro de una transacción que fije el contexto del inquilino con:
  ```sql
  SET LOCAL app.negocio_id = '<uuid>';
  ```
- **Rol de aplicación:** La API y el `worker` deben conectarse exclusivamente con el rol `konta_app` (sin `BYPASSRLS`). Nunca usar el superusuario `postgres` en tiempo de ejecución.
- **Tablas globales, de solo inserción y funciones `SECURITY DEFINER`:**
  - Respetar los permisos mínimos sobre tablas globales (`identidad.usuarios`, `fiscal.reglas_fiscales`, `fiscal.tipos_documento`, `fiscal.feriados`, `planes.planes`, `planes.plan_funciones`, `planes.plan_limites`, etc.).
  - `sistema.auditoria` e `inventario.movimientos` son de **solo inserción** (sin `UPDATE` ni `DELETE` para `konta_app`).
  - Las operaciones que cruzan negocios o toman trabajos de la cola deben usar exclusivamente las funciones `SECURITY DEFINER` acotadas:
    - `identidad.buscar_usuario_por_email`
    - `identidad.sesion_por_refresh`
    - `identidad.negocios_de_usuario`
    - `sistema.tomar_trabajos`
    - `sistema.finalizar_trabajo`
- **Inmutabilidad fiscal:** Está prohibido modificar documentos emitidos (`ventas.documentos` / `compras.documentos`) o declaraciones presentadas (`fiscal.declaraciones`). Las correcciones se realizan mediante anulación o nota de crédito.
- **Migraciones:** Solo hacia adelante. Toda tabla nueva con `negocio_id` debe habilitar y forzar RLS (`ENABLE` + `FORCE ROW LEVEL SECURITY`) y pasar `SELECT * FROM sistema.verificar_rls();` con 0 filas.

## 3. Dinero y redondeo

- **Rust:** Siempre `rust_decimal::Decimal` (nunca `f64` ni `f32`). Serializado como cadena con 2 decimales. Redondeo único *half-up* mediante `domain::Dinero::redondear`.
- **Dart / Flutter:** Siempre centavos enteros (`int`), nunca `double` para cálculos monetarios.

## 4. Seguridad y robustez en Rust

- **Prohibido `unwrap()` y `expect()` fuera de pruebas** (`#[cfg(test)]`). Propagar errores con `?` y contexto claro.
- **Sin credenciales por defecto:** Toda variable obligatoria se valida al arrancar mediante `Config::desde_entorno()`.

## 5. Errores tipados

- Los errores del núcleo se modelan con `domain::DomainError` (usando `thiserror`).
- Prohibido decidir códigos HTTP inspeccionando cadenas de texto de error.

## 6. Verificación antes de fusionar

```bash
cd backend
cargo fmt --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace --all-features --locked
```

En `app/`:

```bash
flutter analyze
flutter test
```
