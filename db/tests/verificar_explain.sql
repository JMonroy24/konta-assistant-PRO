-- Verificación de uso de índice con EXPLAIN (tarea DAT-001)
BEGIN;
SET LOCAL enable_seqscan = off;
SET LOCAL app.negocio_id = '00000000-0000-0000-0000-000000000001';

EXPLAIN (FORMAT TEXT)
SELECT id, fecha, total
FROM ventas.documentos
WHERE negocio_id = '00000000-0000-0000-0000-000000000001'::uuid
  AND fecha >= DATE '2026-01-01'
  AND fecha <= DATE '2026-01-31'
ORDER BY fecha DESC
LIMIT 50;

ROLLBACK;
