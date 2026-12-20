# ADR-006: PostgreSQL 16 como única base de datos del producto

- **Estado:** Aceptada
- **Fecha:** Diciembre 2026
- **Reemplaza / retira:** CouchDB (experimento X1) y stub `control-x0` (experimento X0)

## Contexto

El prototipo académico evaluaba Apache CouchDB con replicación local/remota (X1) frente a un esquema mínimo en PostgreSQL (X0). Para evolucionar hacia una plataforma SaaS multiempresa vendible a PYMES, el sistema requiere:

- Transacciones ACID entre múltiples entidades (por ejemplo, emitir una factura, descontar inventario, consumir cupo de plan, registrar auditoría y encolar el DTE en una sola operación).
- Consultas relacionales para reportes, libros de IVA, cuentas por cobrar/pagar y métricas de uso.
- Aislamiento estricto entre inquilinos (`negocio_id`) aplicado en la propia base de datos.
- Una sola base de datos que operar, respaldar y migrar.

## Decisión

Adoptar **PostgreSQL 16** como única base de datos del producto, usando el esquema de referencia `konta_schema_completo.sql`, organizado en **9 esquemas lógicos**:

1. `identidad`: negocios, usuarios, roles, permisos, membresías, invitaciones, tokens de un solo uso y sesiones por dispositivo.
2. `planes`: planes, funciones, límites, suscripciones, excepciones, uso mensual, pagos y cupones.
3. `catalogo`: unidades de medida, categorías, productos y terceros.
4. `inventario`: bodegas, existencias, movimientos (kardex solo inserción) y conteos.
5. `ventas`: documentos, líneas, pagos y correlativos.
6. `compras`: documentos, líneas y pagos.
7. `fiscal`: tipos de documento, reglas fiscales versionadas, feriados, declaraciones y recordatorios.
8. `facturacion`: envíos DTE y credenciales cifradas.
9. `sistema`: auditoría particionada, idempotencia, trabajos, eventos de pago y configuración.

El aislamiento multiempresa se implementa con **tenencia compartida**, columna `negocio_id`, **llaves foráneas compuestas** `(id, negocio_id)` y **Row Level Security (`ENABLE` + `FORCE ROW LEVEL SECURITY`)** evaluando `SET LOCAL app.negocio_id`. El rol de aplicación `konta_app` opera sin `BYPASSRLS`.

## Alternativas descartadas

- **Mantener CouchDB en el núcleo:** carece de transacciones multi-documento, dificulta los reportes relacionales y una base por cliente no escala operativamente.
- **Arquitectura híbrida (CouchDB + PostgreSQL):** duplica la complejidad operativa y los riesgos de inconsistencia.
- **Una base o un esquema por cliente:** multiplica el costo operativo de las migraciones.

## Consecuencias

- Se retiran del núcleo los artefactos de CouchDB y `control-x0`, archivados en `legacy/`.
- El modo offline se resuelve en el cliente mediante cola local con UUID e `Idempotency-Key` (ADR-009), no mediante replicación de base de datos.
- Toda tabla con `negocio_id` debe tener política RLS verificada automáticamente en CI (`SELECT * FROM sistema.verificar_rls();` debe devolver 0 filas).
