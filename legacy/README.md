# Archivo legacy (experimento X0/X1)

Esta carpeta conserva el material histórico del prototipo académico de **Konta Assistant** con el único fin de referencia:

- `db/couchdb/`: scripts, validadores `validate_doc_update`, índices Mango, vista MapReduce y semillas de Apache CouchDB (experimento X1).
- `db/control-x0/`: esquema SQL inicial del grupo de control X0 en PostgreSQL.
- `control-x0/`: stub en Rust del servidor de control X0.
- `bench/replication_latency.py`: medición de latencia de replicación de CouchDB.

Según **ADR-006**, el producto comercial utiliza **PostgreSQL 16** como única base de datos (`konta_schema_completo.sql`). Nada dentro de `legacy/` forma parte del producto activo ni se despliega en producción.
