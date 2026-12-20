-- =====================================================================================
--  KONTA SaaS — BASE DE DATOS COMPLETA (PostgreSQL 16)
--  Una sola base, todos los negocios en las mismas tablas, aislados por negocio_id + RLS.
--
--  Fuentes: "Plan Maestro de Desarrollo" (sección 15 y 16), "Guía Técnica del Programador"
--  (tablas de inventario, sincronización, reportes y cobro) y esquema X0 del repositorio
--  (reglas fiscales reales de db/control-x0/db/002_seed_reglas.sql).
--
--  Validado: carga completa desde cero en PostgreSQL 16.16 (49 tablas, 17 particiones de auditoría,
--  0 tablas sin RLS) y 25 pruebas de humo correctas (ver konta_pruebas_humo.sql).
--
--  CÓMO EJECUTARLO (base vacía, como superusuario o rol migrador con CREATEROLE):
--      createdb konta
--      psql -v ON_ERROR_STOP=1 -d konta -f konta_schema_completo.sql
--
--  IMPORTANTE
--   * Las funciones SECURITY DEFINER (login, refresh, trabajos) deben pertenecer a un rol que
--     ignore RLS (superusuario, o un rol con BYPASSRLS). Ejecuta este archivo con ese rol.
--   * Este archivo NO fija contraseñas. Después de crearlo:
--         ALTER ROLE konta_app PASSWORD '...';   -- desde tu gestor de secretos
--   * Convenciones de confiabilidad del plan: [P] = por validar con fuente oficial/contador.
--   * Solo hacia adelante: no hay "DROP". Para rehacer, elimina y crea la base de nuevo.
-- =====================================================================================

\set ON_ERROR_STOP on
BEGIN;

-- Roles de base de datos (sin contraseña; se asigna fuera del repositorio)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'konta_app') THEN
    CREATE ROLE konta_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;  -- API y worker
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'konta_soporte') THEN
    CREATE ROLE konta_soporte LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS; -- lectura controlada
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'konta_fiscal') THEN
    CREATE ROLE konta_fiscal LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;  -- administra reglas fiscales
  END IF;
END $$;

-- =====================================================================================
-- 0001 · EXTENSIONES, ESQUEMAS, TIPOS Y FUNCIONES BASE
-- =====================================================================================
CREATE EXTENSION IF NOT EXISTS btree_gist;   -- vigencias sin solapamiento
CREATE EXTENSION IF NOT EXISTS citext;       -- correos sin distinción de mayúsculas
CREATE EXTENSION IF NOT EXISTS pg_trgm;      -- búsqueda por nombre
CREATE EXTENSION IF NOT EXISTS pgcrypto;     -- gen_random_uuid() y cifrado puntual

CREATE SCHEMA identidad;
CREATE SCHEMA planes;
CREATE SCHEMA catalogo;
CREATE SCHEMA inventario;
CREATE SCHEMA ventas;
CREATE SCHEMA compras;
CREATE SCHEMA fiscal;
CREATE SCHEMA facturacion;
CREATE SCHEMA sistema;

CREATE TYPE identidad.tipo_contribuyente AS ENUM ('natural', 'juridica');
CREATE TYPE identidad.ambiente_dte       AS ENUM ('simulacion', 'pruebas', 'produccion');
CREATE TYPE fiscal.tratamiento_iva       AS ENUM ('gravado', 'exento', 'no_sujeto');
CREATE TYPE ventas.estado_documento      AS ENUM ('borrador', 'emitido', 'anulado');
CREATE TYPE inventario.tipo_movimiento   AS ENUM (
  'entrada_compra', 'salida_venta', 'ajuste', 'traslado_salida',
  'traslado_entrada', 'devolucion', 'conteo', 'anulacion');   -- 'anulacion' viene de la Guía (M06)
CREATE TYPE facturacion.estado_dte       AS ENUM (
  'pendiente', 'firmado', 'enviado', 'aceptado', 'rechazado', 'contingencia', 'invalidado');

-- Negocio activo de la transacción (la API lo fija con: SET LOCAL app.negocio_id = '<uuid>')
CREATE FUNCTION sistema.negocio_actual() RETURNS uuid
LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('app.negocio_id', true), '')::uuid $$;

CREATE FUNCTION sistema.set_actualizado_en() RETURNS trigger
LANGUAGE plpgsql AS
$$ BEGIN NEW.actualizado_en := now(); RETURN NEW; END $$;

CREATE FUNCTION sistema.set_actualizada_en() RETURNS trigger   -- para planes.suscripciones
LANGUAGE plpgsql AS
$$ BEGIN NEW.actualizada_en := now(); RETURN NEW; END $$;

-- =====================================================================================
-- 0002 · IDENTIDAD
-- =====================================================================================
CREATE TABLE identidad.negocios (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nombre             text NOT NULL CHECK (length(btrim(nombre)) > 0),
  nit                text,
  nrc                text,
  tipo_contribuyente identidad.tipo_contribuyente NOT NULL,
  moneda             char(3) NOT NULL DEFAULT 'USD',
  zona_horaria       text NOT NULL DEFAULT 'America/El_Salvador',
  ambiente_dte       identidad.ambiente_dte NOT NULL DEFAULT 'simulacion',
  estado             text NOT NULL DEFAULT 'activo' CHECK (estado IN ('activo','suspendido','eliminado')),
  politica_stock     text NOT NULL DEFAULT 'bloquear'
                     CHECK (politica_stock IN ('bloquear','permitir_con_alerta')),   -- Guía INV-002
  -- Datos del emisor para el DTE (complementarios; nullable hasta que el negocio los complete)
  nombre_comercial   text,
  giro               text,
  departamento       text,
  municipio          text,
  direccion          text,
  correo             citext,
  telefono           text,
  creado_en          timestamptz NOT NULL DEFAULT now(),
  actualizado_en     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE identidad.usuarios (               -- global: una persona puede estar en varios negocios
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email               citext NOT NULL UNIQUE CHECK (position('@' in email) > 1),
  password_hash       text NOT NULL CHECK (password_hash LIKE '$argon2id$%'),
  nombre              text NOT NULL,
  email_verificado_en timestamptz,
  activo              boolean NOT NULL DEFAULT true,
  intentos_fallidos   smallint NOT NULL DEFAULT 0,
  bloqueado_hasta     timestamptz,
  es_staff            boolean NOT NULL DEFAULT false,   -- personal de Konta (consola interna)
  creado_en           timestamptz NOT NULL DEFAULT now(),
  actualizado_en      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE identidad.roles    (codigo text PRIMARY KEY, nombre text NOT NULL);
CREATE TABLE identidad.permisos (codigo text PRIMARY KEY, descripcion text NOT NULL);
CREATE TABLE identidad.rol_permisos (
  rol     text NOT NULL REFERENCES identidad.roles(codigo),
  permiso text NOT NULL REFERENCES identidad.permisos(codigo),
  PRIMARY KEY (rol, permiso)
);

CREATE TABLE identidad.membresias (             -- el rol vive aquí, no en usuarios
  usuario_id     uuid NOT NULL REFERENCES identidad.usuarios(id) ON DELETE CASCADE,
  negocio_id     uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  rol            text NOT NULL REFERENCES identidad.roles(codigo),
  es_propietario boolean NOT NULL DEFAULT false,
  estado         text NOT NULL DEFAULT 'activa' CHECK (estado IN ('activa','suspendida')),
  creada_en      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (usuario_id, negocio_id)
);
CREATE UNIQUE INDEX uq_un_propietario ON identidad.membresias (negocio_id) WHERE es_propietario;

CREATE TABLE identidad.invitaciones (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id   uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  email        citext NOT NULL,
  rol          text NOT NULL REFERENCES identidad.roles(codigo),
  hash_token   bytea NOT NULL,
  invitado_por uuid NOT NULL REFERENCES identidad.usuarios(id),
  expira_en    timestamptz NOT NULL,
  aceptada_en  timestamptz
);
CREATE UNIQUE INDEX uq_invitacion_pendiente ON identidad.invitaciones (negocio_id, email)
  WHERE aceptada_en IS NULL;

CREATE TABLE identidad.tokens_un_uso (          -- verificación de correo y recuperación de contraseña
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  usuario_id uuid NOT NULL REFERENCES identidad.usuarios(id) ON DELETE CASCADE,
  proposito  text NOT NULL CHECK (proposito IN ('verificar_correo','recuperar_clave')),
  hash_token bytea NOT NULL,
  expira_en  timestamptz NOT NULL,
  usado_en   timestamptz
);
CREATE INDEX idx_tokens_hash ON identidad.tokens_un_uso (hash_token);

CREATE TABLE identidad.sesiones_dispositivo (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  usuario_id            uuid NOT NULL REFERENCES identidad.usuarios(id) ON DELETE CASCADE,
  negocio_id            uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  dispositivo_id        uuid NOT NULL,                 -- UUID persistido por la app
  nombre                text,
  plataforma            text,
  version_app           text,
  hash_refresh          bytea NOT NULL,                -- SHA-256 del refresh vigente
  hash_refresh_anterior bytea,                         -- para detectar reutilización
  creada_en             timestamptz NOT NULL DEFAULT now(),
  ultimo_uso            timestamptz NOT NULL DEFAULT now(),
  expira_en             timestamptz NOT NULL,
  ip_aproximada         inet,
  revocada_en           timestamptz,
  motivo_revocacion     text
);
CREATE UNIQUE INDEX uq_sesion_activa ON identidad.sesiones_dispositivo (negocio_id, usuario_id, dispositivo_id)
  WHERE revocada_en IS NULL;
CREATE INDEX idx_sesion_hash ON identidad.sesiones_dispositivo (hash_refresh);

-- Claves de integración (función "api" de los planes Negocio y Despacho). COMPLEMENTARIA:
-- el plan define la función pero no la tabla. Solo se guarda el hash; la clave se muestra una vez.
CREATE TABLE identidad.claves_api (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id  uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  nombre      text NOT NULL CHECK (length(btrim(nombre)) > 0),
  prefijo     text NOT NULL,                           -- primeros caracteres visibles para identificarla
  hash_clave  bytea NOT NULL UNIQUE,
  permisos    text[] NOT NULL DEFAULT '{}',
  creada_por  uuid NOT NULL REFERENCES identidad.usuarios(id),
  creada_en   timestamptz NOT NULL DEFAULT now(),
  ultimo_uso  timestamptz,
  expira_en   timestamptz,
  revocada_en timestamptz
);

CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON identidad.negocios
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();
CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON identidad.usuarios
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();

-- Funciones que cruzan negocios (login, refresh, listar negocios del usuario).
-- SECURITY DEFINER acotadas, con search_path fijo y ejecución solo para konta_app.
CREATE FUNCTION identidad.buscar_usuario_por_email(p_email citext)
RETURNS TABLE (id uuid, email citext, password_hash text, nombre text, activo boolean,
               intentos_fallidos smallint, bloqueado_hasta timestamptz,
               email_verificado_en timestamptz, es_staff boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = identidad, public, pg_temp AS $$
  SELECT u.id, u.email, u.password_hash, u.nombre, u.activo, u.intentos_fallidos,
         u.bloqueado_hasta, u.email_verificado_en, u.es_staff
  FROM identidad.usuarios u WHERE u.email = p_email
$$;

CREATE FUNCTION identidad.sesion_por_refresh(p_hash bytea)
RETURNS TABLE (id uuid, usuario_id uuid, negocio_id uuid, dispositivo_id uuid,
               expira_en timestamptz, revocada_en timestamptz, es_refresh_anterior boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = identidad, public, pg_temp AS $$
  SELECT s.id, s.usuario_id, s.negocio_id, s.dispositivo_id, s.expira_en, s.revocada_en,
         (s.hash_refresh_anterior = p_hash AND s.hash_refresh <> p_hash)
  FROM identidad.sesiones_dispositivo s
  WHERE s.hash_refresh = p_hash OR s.hash_refresh_anterior = p_hash
$$;

CREATE FUNCTION identidad.negocios_de_usuario(p_usuario uuid)
RETURNS TABLE (negocio_id uuid, nombre text, rol text, es_propietario boolean, estado_negocio text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = identidad, public, pg_temp AS $$
  SELECT n.id, n.nombre, m.rol, m.es_propietario, n.estado
  FROM identidad.membresias m JOIN identidad.negocios n ON n.id = m.negocio_id
  WHERE m.usuario_id = p_usuario AND m.estado = 'activa' AND n.estado <> 'eliminado'
$$;

-- =====================================================================================
-- 0003 · PLANES Y SUSCRIPCIONES  (planes = datos globales; suscripción = del negocio)
-- =====================================================================================
CREATE TABLE planes.planes (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  codigo         text NOT NULL CHECK (codigo ~ '^[a-z0-9_]+$'),
  version        integer NOT NULL DEFAULT 1,
  nombre         text NOT NULL,
  precio_mensual numeric(10,2) NOT NULL CHECK (precio_mensual >= 0),
  precio_anual   numeric(10,2) NOT NULL CHECK (precio_anual >= 0),
  moneda         char(3) NOT NULL DEFAULT 'USD',
  publico        boolean NOT NULL DEFAULT true,
  vigente_desde  date NOT NULL,
  vigente_hasta  date,
  UNIQUE (codigo, version),
  CHECK (vigente_hasta IS NULL OR vigente_hasta >= vigente_desde)
);

CREATE TABLE planes.plan_funciones (
  plan_id uuid NOT NULL REFERENCES planes.planes(id) ON DELETE CASCADE,
  funcion text NOT NULL,
  PRIMARY KEY (plan_id, funcion)
);

CREATE TABLE planes.plan_limites (
  plan_id uuid NOT NULL REFERENCES planes.planes(id) ON DELETE CASCADE,
  recurso text NOT NULL,
  valor   bigint CHECK (valor IS NULL OR valor >= 0),    -- NULL = ilimitado
  blando  boolean NOT NULL DEFAULT false,
  PRIMARY KEY (plan_id, recurso)
);

CREATE TABLE planes.suscripciones (
  id                       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id               uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  plan_id                  uuid NOT NULL REFERENCES planes.planes(id),
  plan_siguiente_id        uuid REFERENCES planes.planes(id),      -- reducción programada
  estado                   text NOT NULL CHECK (estado IN
                             ('prueba','activa','vencida','gracia','suspendida','cancelada')),
  ciclo                    text NOT NULL CHECK (ciclo IN ('mensual','anual')),
  periodo_inicio           timestamptz NOT NULL,
  periodo_fin              timestamptz NOT NULL,
  prueba_hasta             timestamptz,
  cancelar_al_final        boolean NOT NULL DEFAULT false,
  proveedor_pago           text,
  proveedor_suscripcion_id text,
  creada_en                timestamptz NOT NULL DEFAULT now(),
  actualizada_en           timestamptz NOT NULL DEFAULT now(),
  CHECK (periodo_fin > periodo_inicio)
);
CREATE UNIQUE INDEX uq_suscripcion_vigente ON planes.suscripciones (negocio_id) WHERE estado <> 'cancelada';
CREATE INDEX idx_suscripcion_proveedor ON planes.suscripciones (proveedor_pago, proveedor_suscripcion_id)
  WHERE proveedor_suscripcion_id IS NOT NULL;
CREATE TRIGGER trg_actualizada_en BEFORE UPDATE ON planes.suscripciones
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizada_en();

-- Excepciones / complementos (add-ons): un límite o función puntual para un negocio, con vigencia
CREATE TABLE planes.suscripcion_excepciones (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  tipo       text NOT NULL CHECK (tipo IN ('funcion','limite')),
  clave      text NOT NULL,
  valor      bigint,                                   -- para límites
  habilitada boolean NOT NULL DEFAULT true,
  motivo     text NOT NULL CHECK (length(motivo) > 0),
  creada_por uuid NOT NULL REFERENCES identidad.usuarios(id),
  vence_en   timestamptz
);
CREATE INDEX idx_excepciones_negocio ON planes.suscripcion_excepciones (negocio_id, tipo, clave);

CREATE TABLE planes.uso_mensual (
  negocio_id uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  recurso    text NOT NULL,
  periodo    text NOT NULL CHECK (periodo ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  cantidad   bigint NOT NULL DEFAULT 0 CHECK (cantidad >= 0),
  PRIMARY KEY (negocio_id, recurso, periodo)
);

CREATE TABLE planes.pagos (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id        uuid NOT NULL REFERENCES identidad.negocios(id),
  suscripcion_id    uuid NOT NULL REFERENCES planes.suscripciones(id),
  monto             numeric(14,2) NOT NULL CHECK (monto >= 0),
  moneda            char(3) NOT NULL DEFAULT 'USD',
  estado            text NOT NULL CHECK (estado IN ('pendiente','pagado','fallido','reembolsado')),
  proveedor         text NOT NULL,
  proveedor_pago_id text NOT NULL,
  periodo_desde     date NOT NULL,
  periodo_hasta     date NOT NULL,
  creado_en         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (proveedor, proveedor_pago_id),
  CHECK (periodo_hasta >= periodo_desde)
);
CREATE INDEX idx_pagos_negocio ON planes.pagos (negocio_id, creado_en DESC);

CREATE TABLE planes.cupones (
  codigo        text PRIMARY KEY,
  porcentaje    numeric(5,2) CHECK (porcentaje BETWEEN 0 AND 100),
  monto         numeric(10,2) CHECK (monto >= 0),
  vigente_hasta date,
  usos_maximos  integer,
  usos          integer NOT NULL DEFAULT 0,
  CHECK ((porcentaje IS NOT NULL) <> (monto IS NOT NULL)),
  CHECK (usos_maximos IS NULL OR usos <= usos_maximos)
);

-- Consumo atómico del cupo mensual (sección 15.4). Se llama dentro de la MISMA transacción que
-- crea el documento. Devuelve la cantidad acumulada, o NULL si el límite se excedería.
-- p_limite NULL = ilimitado.
CREATE FUNCTION planes.consumir_uso(p_negocio uuid, p_recurso text, p_periodo text,
                                    p_limite bigint, p_cantidad bigint DEFAULT 1)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_cantidad bigint;
BEGIN
  IF p_limite IS NOT NULL AND p_cantidad > p_limite THEN RETURN NULL; END IF;
  INSERT INTO planes.uso_mensual AS u (negocio_id, recurso, periodo, cantidad)
  VALUES (p_negocio, p_recurso, p_periodo, p_cantidad)
  ON CONFLICT (negocio_id, recurso, periodo)
  DO UPDATE SET cantidad = u.cantidad + p_cantidad
     WHERE p_limite IS NULL OR u.cantidad + p_cantidad <= p_limite
  RETURNING u.cantidad INTO v_cantidad;
  RETURN v_cantidad;          -- NULL = límite excedido
END $$;

-- =====================================================================================
-- 0004 · CATÁLOGO Y TERCEROS
-- =====================================================================================
CREATE TABLE catalogo.unidades_medida (codigo text PRIMARY KEY, nombre text NOT NULL);   -- global

CREATE TABLE catalogo.categorias (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  nombre     text NOT NULL,
  padre_id   uuid,
  UNIQUE (id, negocio_id),
  UNIQUE (negocio_id, nombre),
  FOREIGN KEY (padre_id, negocio_id) REFERENCES catalogo.categorias (id, negocio_id)
);

CREATE TABLE catalogo.productos (
  id                  uuid PRIMARY KEY,                       -- puede nacer en el cliente
  negocio_id          uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  sku                 text NOT NULL CHECK (length(btrim(sku)) > 0),
  codigo_barras       text,
  nombre              text NOT NULL CHECK (length(btrim(nombre)) > 0),
  descripcion         text,
  categoria_id        uuid,
  unidad              text NOT NULL REFERENCES catalogo.unidades_medida(codigo),
  tipo                text NOT NULL CHECK (tipo IN ('bien','servicio')),
  tratamiento_iva     fiscal.tratamiento_iva NOT NULL DEFAULT 'gravado',
  precio_venta        numeric(14,4) NOT NULL CHECK (precio_venta >= 0),
  costo_promedio      numeric(14,4) NOT NULL DEFAULT 0 CHECK (costo_promedio >= 0),
  controla_inventario boolean NOT NULL DEFAULT false,
  stock_minimo        numeric(14,4) NOT NULL DEFAULT 0,
  activo              boolean NOT NULL DEFAULT true,
  version             integer NOT NULL DEFAULT 1,
  creado_en           timestamptz NOT NULL DEFAULT now(),
  actualizado_en      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, negocio_id),
  UNIQUE (negocio_id, sku),
  FOREIGN KEY (categoria_id, negocio_id) REFERENCES catalogo.categorias (id, negocio_id),
  CONSTRAINT servicio_sin_inventario CHECK (tipo = 'bien' OR NOT controla_inventario)
);

CREATE TABLE catalogo.terceros (                 -- clientes y proveedores en una sola tabla
  id               uuid PRIMARY KEY,
  negocio_id       uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  es_cliente       boolean NOT NULL DEFAULT false,
  es_proveedor     boolean NOT NULL DEFAULT false,
  tipo_persona     text NOT NULL CHECK (tipo_persona IN ('natural','juridica')),
  nombre           text NOT NULL CHECK (length(btrim(nombre)) > 0),
  nombre_comercial text,
  nit text, nrc text, dui text, giro text,
  departamento text, municipio text, direccion text,
  correo           citext, telefono text,
  dias_credito     smallint NOT NULL DEFAULT 0 CHECK (dias_credito >= 0),
  activo           boolean NOT NULL DEFAULT true,
  version          integer NOT NULL DEFAULT 1,
  creado_en        timestamptz NOT NULL DEFAULT now(),
  actualizado_en   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, negocio_id),
  CONSTRAINT es_algo CHECK (es_cliente OR es_proveedor)
);
CREATE UNIQUE INDEX uq_tercero_nit ON catalogo.terceros (negocio_id, nit) WHERE nit IS NOT NULL;

CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON catalogo.productos
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();
CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON catalogo.terceros
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();

-- =====================================================================================
-- 0005 · INVENTARIO
-- =====================================================================================
CREATE TABLE inventario.bodegas (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id        uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  nombre            text NOT NULL,
  es_predeterminada boolean NOT NULL DEFAULT false,
  activa            boolean NOT NULL DEFAULT true,
  UNIQUE (id, negocio_id),
  UNIQUE (negocio_id, nombre)
);
CREATE UNIQUE INDEX uq_bodega_predeterminada ON inventario.bodegas (negocio_id) WHERE es_predeterminada;

CREATE TABLE inventario.existencias (            -- derivada de movimientos; se actualiza en la misma transacción
  negocio_id     uuid NOT NULL,
  producto_id    uuid NOT NULL,
  bodega_id      uuid NOT NULL,
  cantidad       numeric(14,4) NOT NULL DEFAULT 0,
  costo_promedio numeric(14,4) NOT NULL DEFAULT 0,
  actualizado_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (negocio_id, producto_id, bodega_id),
  FOREIGN KEY (producto_id, negocio_id) REFERENCES catalogo.productos (id, negocio_id),
  FOREIGN KEY (bodega_id,   negocio_id) REFERENCES inventario.bodegas (id, negocio_id)
);
CREATE INDEX idx_existencias_bodega ON inventario.existencias (negocio_id, bodega_id);

CREATE TABLE inventario.movimientos (            -- kardex: solo inserción
  id               uuid PRIMARY KEY,             -- puede nacer en el cliente
  negocio_id       uuid NOT NULL,
  producto_id      uuid NOT NULL,
  bodega_id        uuid NOT NULL,
  tipo             inventario.tipo_movimiento NOT NULL,
  cantidad         numeric(14,4) NOT NULL CHECK (cantidad <> 0),   -- con signo: + entra, - sale
  costo_unitario   numeric(14,4) NOT NULL DEFAULT 0,
  saldo_despues    numeric(14,4) NOT NULL,       -- existencia resultante (Guía M06, para conciliar)
  documento_tipo   text,                         -- 'venta', 'compra', 'ajuste'...
  documento_id     uuid,
  linea_id         uuid,
  motivo           text,
  requiere_revision boolean NOT NULL DEFAULT false,  -- venta offline que dejó stock negativo (Guía M06)
  creado_por       uuid NOT NULL,
  creado_en        timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (producto_id, negocio_id) REFERENCES catalogo.productos (id, negocio_id),
  FOREIGN KEY (bodega_id,   negocio_id) REFERENCES inventario.bodegas (id, negocio_id),
  CONSTRAINT signo_segun_tipo CHECK (
    (tipo IN ('entrada_compra','traslado_entrada') AND cantidad > 0) OR
    (tipo IN ('salida_venta','traslado_salida')    AND cantidad < 0) OR
    tipo IN ('ajuste','conteo','devolucion','anulacion'))
);
CREATE INDEX idx_mov_kardex    ON inventario.movimientos (negocio_id, producto_id, creado_en DESC);
CREATE INDEX idx_mov_documento ON inventario.movimientos (documento_id);

-- Conteo físico (Guía INV-007): foto de la existencia al abrir; ajustes por diferencia al cerrar
CREATE TABLE inventario.conteos (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id  uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  bodega_id   uuid NOT NULL,
  estado      text NOT NULL DEFAULT 'abierto' CHECK (estado IN ('abierto','cerrado','cancelado')),
  abierto_por uuid NOT NULL,
  abierto_en  timestamptz NOT NULL DEFAULT now(),
  cerrado_por uuid,
  cerrado_en  timestamptz,
  UNIQUE (id, negocio_id),
  FOREIGN KEY (bodega_id, negocio_id) REFERENCES inventario.bodegas (id, negocio_id),
  CONSTRAINT cierre_coherente CHECK (estado = 'abierto' OR cerrado_en IS NOT NULL OR estado = 'cancelado')
);
CREATE UNIQUE INDEX uq_conteo_abierto ON inventario.conteos (negocio_id, bodega_id) WHERE estado = 'abierto';

CREATE TABLE inventario.conteo_lineas (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id       uuid NOT NULL,
  conteo_id        uuid NOT NULL,
  producto_id      uuid NOT NULL,
  cantidad_sistema numeric(14,4) NOT NULL,
  cantidad_contada numeric(14,4) CHECK (cantidad_contada IS NULL OR cantidad_contada >= 0),
  UNIQUE (conteo_id, producto_id),
  FOREIGN KEY (conteo_id,   negocio_id) REFERENCES inventario.conteos (id, negocio_id) ON DELETE CASCADE,
  FOREIGN KEY (producto_id, negocio_id) REFERENCES catalogo.productos (id, negocio_id)
);

-- Conciliación nocturna: existencias contra la suma de movimientos (debe devolver 0 filas)
CREATE VIEW inventario.v_conciliacion WITH (security_invoker = true) AS
SELECT e.negocio_id, e.producto_id, e.bodega_id,
       e.cantidad AS cantidad_existencia,
       COALESCE(m.suma, 0) AS cantidad_movimientos,
       e.cantidad - COALESCE(m.suma, 0) AS diferencia
FROM inventario.existencias e
LEFT JOIN (SELECT negocio_id, producto_id, bodega_id, sum(cantidad) AS suma
           FROM inventario.movimientos GROUP BY 1, 2, 3) m
  USING (negocio_id, producto_id, bodega_id)
WHERE e.cantidad <> COALESCE(m.suma, 0);

-- =====================================================================================
-- 0006 · FISCAL  (catálogos globales + declaraciones y recordatorios por negocio)
-- =====================================================================================
CREATE TABLE fiscal.tipos_documento (            -- catálogo global; códigos según catálogo oficial [P]
  codigo                   text PRIMARY KEY,
  nombre                   text NOT NULL,
  requiere_receptor_fiscal boolean NOT NULL DEFAULT false,
  es_exportacion           boolean NOT NULL DEFAULT false,
  activo                   boolean NOT NULL DEFAULT true
);

CREATE TABLE fiscal.feriados (fecha date PRIMARY KEY, nombre text NOT NULL);

CREATE TABLE fiscal.reglas_fiscales (            -- global, versionada, sin vigencias solapadas
  id                 text PRIMARY KEY,           -- 'regla:<codigo>:v<version>'
  codigo             text NOT NULL CHECK (codigo ~ '^[a-z0-9_]+$'),
  version            integer NOT NULL CHECK (version >= 1),
  descripcion        text,
  parametros         jsonb NOT NULL CHECK (jsonb_typeof(parametros) = 'object'),
  vigencia_desde     date NOT NULL,
  vigencia_hasta     date,
  fuente_normativa   text NOT NULL CHECK (length(fuente_normativa) >= 5),
  verificada         boolean NOT NULL DEFAULT false,
  verificada_por     text,
  fecha_verificacion date,
  vigencia           daterange GENERATED ALWAYS AS (daterange(vigencia_desde, vigencia_hasta, '[]')) STORED,
  creado_en          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT id_coherente        CHECK (id = 'regla:' || codigo || ':v' || version),
  CONSTRAINT vigencia_ordenada   CHECK (vigencia_hasta IS NULL OR vigencia_hasta >= vigencia_desde),
  CONSTRAINT verificada_completa CHECK (NOT verificada OR (verificada_por IS NOT NULL AND fecha_verificacion IS NOT NULL)),
  UNIQUE (codigo, version),
  EXCLUDE USING gist (codigo WITH =, vigencia WITH &&)
);

CREATE TABLE fiscal.declaraciones (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id         uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  obligacion         text NOT NULL CHECK (obligacion IN ('iva_f07','pago_cuenta_f14','renta_anual_f11')),
  periodo            text NOT NULL CHECK (periodo ~ '^\d{4}(-(0[1-9]|1[0-2]))?$'),
  montos             jsonb NOT NULL CHECK (jsonb_typeof(montos) = 'object'),
  reglas_usadas      text[] NOT NULL DEFAULT '{}',       -- ids de reglas, para reproducir el cálculo
  estado             text NOT NULL DEFAULT 'borrador' CHECK (estado IN ('borrador','presentada')),
  fecha_presentacion date,
  version            integer NOT NULL DEFAULT 1,
  creado_en          timestamptz NOT NULL DEFAULT now(),
  actualizado_en     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT fecha_si_presentada CHECK (estado <> 'presentada' OR fecha_presentacion IS NOT NULL)
);
CREATE UNIQUE INDEX uq_declaracion_presentada ON fiscal.declaraciones (negocio_id, obligacion, periodo)
  WHERE estado = 'presentada';
CREATE UNIQUE INDEX uq_declaracion_borrador ON fiscal.declaraciones (negocio_id, obligacion, periodo)
  WHERE estado = 'borrador';                               -- Guía FIS-007: no duplicar borradores
CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON fiscal.declaraciones
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();

-- Una declaración presentada no se recalcula ni se edita (Guía FIS-007)
CREATE FUNCTION fiscal.proteger_declaracion_presentada() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.estado = 'presentada' AND (
       NEW.montos IS DISTINCT FROM OLD.montos OR NEW.reglas_usadas IS DISTINCT FROM OLD.reglas_usadas
    OR NEW.periodo IS DISTINCT FROM OLD.periodo OR NEW.obligacion IS DISTINCT FROM OLD.obligacion
    OR NEW.estado <> 'presentada' OR NEW.fecha_presentacion IS DISTINCT FROM OLD.fecha_presentacion)
  THEN RAISE EXCEPTION 'Una declaración presentada no se modifica';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_proteger_presentada BEFORE UPDATE ON fiscal.declaraciones
  FOR EACH ROW EXECUTE FUNCTION fiscal.proteger_declaracion_presentada();

CREATE TABLE fiscal.recordatorios (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id   uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  obligacion   text NOT NULL CHECK (obligacion IN ('iva_f07','pago_cuenta_f14','renta_anual_f11')),
  periodo      text NOT NULL,
  fecha_limite date NOT NULL,
  estado       text NOT NULL DEFAULT 'pendiente' CHECK (estado IN ('pendiente','enviado','cumplido')),
  creado_en    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (negocio_id, obligacion, periodo)
);

-- =====================================================================================
-- 0007 · VENTAS Y COMPRAS
-- =====================================================================================
CREATE TABLE ventas.documentos (
  id                      uuid PRIMARY KEY,              -- generado en el cliente: idempotencia
  negocio_id              uuid NOT NULL REFERENCES identidad.negocios(id),
  tipo_documento          text NOT NULL REFERENCES fiscal.tipos_documento(codigo),
  serie                   text NOT NULL DEFAULT 'A',
  numero                  bigint,                        -- NULL mientras es borrador
  estado                  ventas.estado_documento NOT NULL DEFAULT 'borrador',
  fecha                   date NOT NULL,
  cliente_id              uuid,
  condicion_pago          text NOT NULL DEFAULT 'contado' CHECK (condicion_pago IN ('contado','credito')),
  fecha_vencimiento       date,
  moneda                  char(3) NOT NULL DEFAULT 'USD',
  subtotal                numeric(14,2) NOT NULL CHECK (subtotal >= 0),
  descuento               numeric(14,2) NOT NULL DEFAULT 0 CHECK (descuento >= 0),
  base_gravada            numeric(14,2) NOT NULL DEFAULT 0 CHECK (base_gravada >= 0),
  base_exenta             numeric(14,2) NOT NULL DEFAULT 0 CHECK (base_exenta >= 0),
  base_no_sujeta          numeric(14,2) NOT NULL DEFAULT 0 CHECK (base_no_sujeta >= 0),
  iva                     numeric(14,2) NOT NULL DEFAULT 0 CHECK (iva >= 0),
  retencion               numeric(14,2) NOT NULL DEFAULT 0 CHECK (retencion >= 0),
  total                   numeric(14,2) NOT NULL CHECK (total >= 0),
  saldo                   numeric(14,2) NOT NULL CHECK (saldo >= 0),
  referencia_documento_id uuid,                          -- nota de crédito que referencia otro documento
  observaciones           text,
  anulado_en              timestamptz,
  motivo_anulacion        text,
  creado_por              uuid NOT NULL,
  origen                  text NOT NULL CHECK (origen IN ('app','web','api','importacion')),
  dispositivo_id          uuid,
  version                 integer NOT NULL DEFAULT 1,
  creado_en               timestamptz NOT NULL DEFAULT now(),
  actualizado_en          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, negocio_id),
  FOREIGN KEY (cliente_id, negocio_id) REFERENCES catalogo.terceros (id, negocio_id),
  FOREIGN KEY (referencia_documento_id, negocio_id) REFERENCES ventas.documentos (id, negocio_id),
  CONSTRAINT numero_si_emitido  CHECK (estado = 'borrador' OR numero IS NOT NULL),
  CONSTRAINT total_coherente    CHECK (total = base_gravada + base_exenta + base_no_sujeta + iva - retencion),
  CONSTRAINT saldo_valido       CHECK (saldo <= total),
  CONSTRAINT anulado_con_motivo CHECK (estado <> 'anulado' OR motivo_anulacion IS NOT NULL)
);
CREATE UNIQUE INDEX uq_ventas_numero ON ventas.documentos (negocio_id, tipo_documento, serie, numero)
  WHERE numero IS NOT NULL;
CREATE INDEX idx_ventas_fecha       ON ventas.documentos (negocio_id, fecha DESC);
CREATE INDEX idx_ventas_cliente     ON ventas.documentos (negocio_id, cliente_id, fecha DESC);
CREATE INDEX idx_ventas_por_cobrar  ON ventas.documentos (negocio_id, fecha_vencimiento) WHERE saldo > 0;

CREATE TABLE ventas.lineas (
  id              uuid PRIMARY KEY,
  negocio_id      uuid NOT NULL,
  documento_id    uuid NOT NULL,
  numero_linea    smallint NOT NULL CHECK (numero_linea > 0),
  producto_id     uuid,                                  -- NULL = línea libre
  descripcion     text NOT NULL CHECK (length(btrim(descripcion)) > 0),
  cantidad        numeric(14,4) NOT NULL CHECK (cantidad > 0),
  precio_unitario numeric(14,4) NOT NULL CHECK (precio_unitario >= 0),
  descuento       numeric(14,2) NOT NULL DEFAULT 0 CHECK (descuento >= 0),
  tratamiento_iva fiscal.tratamiento_iva NOT NULL,
  tasa_iva        numeric(7,4) NOT NULL CHECK (tasa_iva >= 0),     -- congelada al emitir
  importe         numeric(14,2) NOT NULL CHECK (importe >= 0),
  iva             numeric(14,2) NOT NULL CHECK (iva >= 0),
  costo_unitario  numeric(14,4),                                   -- para utilidad bruta
  UNIQUE (documento_id, numero_linea),
  FOREIGN KEY (documento_id, negocio_id) REFERENCES ventas.documentos (id, negocio_id) ON DELETE CASCADE,
  FOREIGN KEY (producto_id,  negocio_id) REFERENCES catalogo.productos (id, negocio_id)
);
CREATE INDEX idx_vlineas_producto ON ventas.lineas (negocio_id, producto_id);

CREATE TABLE ventas.pagos (
  id           uuid PRIMARY KEY,
  negocio_id   uuid NOT NULL,
  documento_id uuid NOT NULL,
  fecha        date NOT NULL,
  forma        text NOT NULL CHECK (forma IN ('efectivo','tarjeta','transferencia','cheque','otro')),
  monto        numeric(14,2) NOT NULL CHECK (monto > 0),
  referencia   text,
  creado_por   uuid NOT NULL,
  creado_en    timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (documento_id, negocio_id) REFERENCES ventas.documentos (id, negocio_id)
);
CREATE INDEX idx_vpagos_documento ON ventas.pagos (negocio_id, documento_id);

CREATE TABLE ventas.correlativos (
  negocio_id     uuid NOT NULL REFERENCES identidad.negocios(id),
  tipo_documento text NOT NULL REFERENCES fiscal.tipos_documento(codigo),
  serie          text NOT NULL,
  ultimo         bigint NOT NULL DEFAULT 0,
  PRIMARY KEY (negocio_id, tipo_documento, serie)
);

-- Asignación de número sin saltos ni duplicados: el UPSERT bloquea la fila hasta confirmar la
-- transacción. Llamar DENTRO de la transacción que emite el documento.
CREATE FUNCTION ventas.siguiente_correlativo(p_negocio uuid, p_tipo text, p_serie text DEFAULT 'A')
RETURNS bigint LANGUAGE sql AS $$
  INSERT INTO ventas.correlativos AS c (negocio_id, tipo_documento, serie, ultimo)
  VALUES (p_negocio, p_tipo, p_serie, 1)
  ON CONFLICT (negocio_id, tipo_documento, serie) DO UPDATE SET ultimo = c.ultimo + 1
  RETURNING c.ultimo
$$;

-- Un documento emitido no se modifica; se anula o se emite nota de crédito
CREATE FUNCTION ventas.proteger_documento_emitido() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.estado <> 'borrador' AND (
        NEW.total IS DISTINCT FROM OLD.total OR NEW.iva IS DISTINCT FROM OLD.iva
     OR NEW.fecha IS DISTINCT FROM OLD.fecha OR NEW.cliente_id IS DISTINCT FROM OLD.cliente_id
     OR NEW.numero IS DISTINCT FROM OLD.numero OR NEW.tipo_documento IS DISTINCT FROM OLD.tipo_documento)
  THEN RAISE EXCEPTION 'Un documento emitido no se modifica; anule o emita una nota de crédito';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_proteger_emitido BEFORE UPDATE ON ventas.documentos
  FOR EACH ROW EXECUTE FUNCTION ventas.proteger_documento_emitido();
CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON ventas.documentos
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();

-- ------------------------------ COMPRAS ------------------------------
-- Misma estructura que ventas, con: proveedor_id, serie/numero del proveedor obligatorios,
-- fecha_recepcion y credito_fiscal (IVA recuperable). No hay tabla de correlativos propia.
CREATE TABLE compras.documentos (
  id                      uuid PRIMARY KEY,
  negocio_id              uuid NOT NULL REFERENCES identidad.negocios(id),
  tipo_documento          text NOT NULL REFERENCES fiscal.tipos_documento(codigo),
  proveedor_id            uuid NOT NULL,
  serie_proveedor         text NOT NULL CHECK (length(btrim(serie_proveedor)) > 0),
  numero_proveedor        text NOT NULL CHECK (length(btrim(numero_proveedor)) > 0),
  estado                  ventas.estado_documento NOT NULL DEFAULT 'borrador',
  fecha                   date NOT NULL,
  fecha_recepcion         date,
  condicion_pago          text NOT NULL DEFAULT 'contado' CHECK (condicion_pago IN ('contado','credito')),
  fecha_vencimiento       date,
  moneda                  char(3) NOT NULL DEFAULT 'USD',
  subtotal                numeric(14,2) NOT NULL CHECK (subtotal >= 0),
  descuento               numeric(14,2) NOT NULL DEFAULT 0 CHECK (descuento >= 0),
  base_gravada            numeric(14,2) NOT NULL DEFAULT 0 CHECK (base_gravada >= 0),
  base_exenta             numeric(14,2) NOT NULL DEFAULT 0 CHECK (base_exenta >= 0),
  base_no_sujeta          numeric(14,2) NOT NULL DEFAULT 0 CHECK (base_no_sujeta >= 0),
  iva                     numeric(14,2) NOT NULL DEFAULT 0 CHECK (iva >= 0),
  credito_fiscal          numeric(14,2) NOT NULL DEFAULT 0 CHECK (credito_fiscal >= 0),   -- IVA recuperable
  retencion               numeric(14,2) NOT NULL DEFAULT 0 CHECK (retencion >= 0),
  total                   numeric(14,2) NOT NULL CHECK (total >= 0),
  saldo                   numeric(14,2) NOT NULL CHECK (saldo >= 0),
  referencia_documento_id uuid,
  observaciones           text,
  anulado_en              timestamptz,
  motivo_anulacion        text,
  creado_por              uuid NOT NULL,
  origen                  text NOT NULL CHECK (origen IN ('app','web','api','importacion')),
  dispositivo_id          uuid,
  version                 integer NOT NULL DEFAULT 1,
  creado_en               timestamptz NOT NULL DEFAULT now(),
  actualizado_en          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, negocio_id),
  UNIQUE (negocio_id, proveedor_id, tipo_documento, numero_proveedor),
  FOREIGN KEY (proveedor_id, negocio_id) REFERENCES catalogo.terceros (id, negocio_id),
  FOREIGN KEY (referencia_documento_id, negocio_id) REFERENCES compras.documentos (id, negocio_id),
  CONSTRAINT total_coherente    CHECK (total = base_gravada + base_exenta + base_no_sujeta + iva - retencion),
  CONSTRAINT saldo_valido       CHECK (saldo <= total),
  CONSTRAINT credito_valido     CHECK (credito_fiscal <= iva),
  CONSTRAINT anulado_con_motivo CHECK (estado <> 'anulado' OR motivo_anulacion IS NOT NULL)
);
CREATE INDEX idx_compras_fecha     ON compras.documentos (negocio_id, fecha DESC);
CREATE INDEX idx_compras_proveedor ON compras.documentos (negocio_id, proveedor_id, fecha DESC);
CREATE INDEX idx_compras_por_pagar ON compras.documentos (negocio_id, fecha_vencimiento) WHERE saldo > 0;

CREATE TABLE compras.lineas (
  id              uuid PRIMARY KEY,
  negocio_id      uuid NOT NULL,
  documento_id    uuid NOT NULL,
  numero_linea    smallint NOT NULL CHECK (numero_linea > 0),
  producto_id     uuid,
  descripcion     text NOT NULL CHECK (length(btrim(descripcion)) > 0),
  cantidad        numeric(14,4) NOT NULL CHECK (cantidad > 0),
  precio_unitario numeric(14,4) NOT NULL CHECK (precio_unitario >= 0),   -- costo de compra
  descuento       numeric(14,2) NOT NULL DEFAULT 0 CHECK (descuento >= 0),
  tratamiento_iva fiscal.tratamiento_iva NOT NULL,
  tasa_iva        numeric(7,4) NOT NULL CHECK (tasa_iva >= 0),
  importe         numeric(14,2) NOT NULL CHECK (importe >= 0),
  iva             numeric(14,2) NOT NULL CHECK (iva >= 0),
  UNIQUE (documento_id, numero_linea),
  FOREIGN KEY (documento_id, negocio_id) REFERENCES compras.documentos (id, negocio_id) ON DELETE CASCADE,
  FOREIGN KEY (producto_id,  negocio_id) REFERENCES catalogo.productos (id, negocio_id)
);
CREATE INDEX idx_clineas_producto ON compras.lineas (negocio_id, producto_id);

CREATE TABLE compras.pagos (
  id           uuid PRIMARY KEY,
  negocio_id   uuid NOT NULL,
  documento_id uuid NOT NULL,
  fecha        date NOT NULL,
  forma        text NOT NULL CHECK (forma IN ('efectivo','tarjeta','transferencia','cheque','otro')),
  monto        numeric(14,2) NOT NULL CHECK (monto > 0),
  referencia   text,
  creado_por   uuid NOT NULL,
  creado_en    timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (documento_id, negocio_id) REFERENCES compras.documentos (id, negocio_id)
);
CREATE INDEX idx_cpagos_documento ON compras.pagos (negocio_id, documento_id);

CREATE FUNCTION compras.proteger_documento_emitido() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.estado <> 'borrador' AND (
        NEW.total IS DISTINCT FROM OLD.total OR NEW.iva IS DISTINCT FROM OLD.iva
     OR NEW.fecha IS DISTINCT FROM OLD.fecha OR NEW.proveedor_id IS DISTINCT FROM OLD.proveedor_id
     OR NEW.numero_proveedor IS DISTINCT FROM OLD.numero_proveedor
     OR NEW.tipo_documento IS DISTINCT FROM OLD.tipo_documento)
  THEN RAISE EXCEPTION 'Un documento de compra emitido no se modifica; anúlelo o registre una nota de crédito';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_proteger_emitido BEFORE UPDATE ON compras.documentos
  FOR EACH ROW EXECUTE FUNCTION compras.proteger_documento_emitido();
CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON compras.documentos
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();

-- Reporte de IVA mensual. security_invoker = true: respeta RLS del usuario que consulta (PG ≥ 15)
CREATE VIEW fiscal.v_iva_mensual WITH (security_invoker = true) AS
SELECT negocio_id, to_char(fecha, 'YYYY-MM') AS periodo, 'venta'::text AS direccion,
       sum(base_gravada) AS base, sum(iva) AS iva, sum(total) AS total, count(*) AS documentos
FROM ventas.documentos WHERE estado = 'emitido' GROUP BY 1, 2
UNION ALL
SELECT negocio_id, to_char(fecha, 'YYYY-MM'), 'compra',
       sum(base_gravada), sum(iva), sum(total), count(*)
FROM compras.documentos WHERE estado = 'emitido' GROUP BY 1, 2;

-- =====================================================================================
-- 0008 · FACTURACIÓN ELECTRÓNICA (DTE)
-- =====================================================================================
CREATE TABLE facturacion.dte_envios (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id        uuid NOT NULL REFERENCES identidad.negocios(id),
  documento_id      uuid NOT NULL,
  codigo_generacion uuid NOT NULL UNIQUE,              -- clave de idempotencia ante el servicio
  ambiente          identidad.ambiente_dte NOT NULL,
  estado            facturacion.estado_dte NOT NULL DEFAULT 'pendiente',
  numero_control    text,
  json_dte          jsonb,
  sello_recepcion   text,
  respuesta         jsonb,
  intentos          smallint NOT NULL DEFAULT 0,
  ultimo_error      text,
  proximo_intento   timestamptz,
  creado_en         timestamptz NOT NULL DEFAULT now(),
  actualizado_en    timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (documento_id, negocio_id) REFERENCES ventas.documentos (id, negocio_id),
  CONSTRAINT sello_si_aceptado CHECK (estado <> 'aceptado' OR sello_recepcion IS NOT NULL),
  CONSTRAINT json_si_firmado   CHECK (estado IN ('pendiente','rechazado') OR json_dte IS NOT NULL)
);
CREATE INDEX idx_dte_cola ON facturacion.dte_envios (estado, proximo_intento)
  WHERE estado IN ('pendiente','firmado','contingencia');
CREATE INDEX idx_dte_documento ON facturacion.dte_envios (negocio_id, documento_id);
CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON facturacion.dte_envios
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();

CREATE TABLE facturacion.credenciales_dte (               -- siempre cifradas; nunca en claro
  negocio_id          uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  ambiente            identidad.ambiente_dte NOT NULL,
  usuario_cifrado     bytea NOT NULL,
  secreto_cifrado     bytea NOT NULL,
  certificado_cifrado bytea,
  clave_datos_cifrada bytea NOT NULL,                     -- clave de datos del negocio, protegida por la clave maestra
  version_clave       integer NOT NULL,
  actualizado_en      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (negocio_id, ambiente)
);
CREATE TRIGGER trg_actualizado_en BEFORE UPDATE ON facturacion.credenciales_dte
  FOR EACH ROW EXECUTE FUNCTION sistema.set_actualizado_en();

-- =====================================================================================
-- 0009 · SISTEMA (auditoría, idempotencia, trabajos, pagos de pasarela, sincronización, adjuntos)
-- =====================================================================================
CREATE TABLE sistema.auditoria (
  id         bigint GENERATED ALWAYS AS IDENTITY,
  negocio_id uuid,                                    -- NULL = evento de plataforma
  usuario_id uuid,
  sesion_id  uuid,
  request_id uuid,
  accion     text NOT NULL,
  entidad    text NOT NULL,
  entidad_id text,
  antes      jsonb,
  despues    jsonb,
  ip         inet,
  creado_en  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (id, creado_en)
) PARTITION BY RANGE (creado_en);                      -- una partición por mes
CREATE INDEX idx_auditoria_negocio ON sistema.auditoria (negocio_id, creado_en DESC);
CREATE INDEX idx_auditoria_entidad ON sistema.auditoria (entidad, entidad_id);
CREATE INDEX idx_auditoria_brin    ON sistema.auditoria USING brin (creado_en);   -- Guía: índice mínimo para rangos

-- Partición de seguridad: si falta la partición del mes, el INSERT de auditoría NO debe tumbar la
-- operación de negocio. Monitorear que esta partición esté vacía (ver crear_particion_auditoria).
CREATE TABLE sistema.auditoria_default PARTITION OF sistema.auditoria DEFAULT;

-- Crea (si no existe) la partición del mes indicado. Ejecutar mensualmente desde el worker.
-- Si auditoria_default ya contiene filas de ese mes, hay que moverlas antes de crear la partición.
CREATE FUNCTION sistema.crear_particion_auditoria(p_mes date) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = sistema, pg_temp AS $$
DECLARE
  v_ini    timestamptz := (date_trunc('month', p_mes)::date)::timestamp AT TIME ZONE 'UTC';
  v_fin    timestamptz := ((date_trunc('month', p_mes) + interval '1 month')::date)::timestamp AT TIME ZONE 'UTC';
  v_nombre text := 'auditoria_' || to_char(p_mes, 'YYYY_MM');
BEGIN
  IF to_regclass('sistema.' || quote_ident(v_nombre)) IS NULL THEN
    EXECUTE format('CREATE TABLE sistema.%I PARTITION OF sistema.auditoria FOR VALUES FROM (%L) TO (%L)',
                   v_nombre, v_ini, v_fin);
    -- Las particiones no heredan RLS: nadie, salvo el dueño, las toca directamente (solo vía la tabla padre)
    EXECUTE format('REVOKE ALL ON sistema.%I FROM PUBLIC, konta_app, konta_soporte, konta_fiscal', v_nombre);
  END IF;
  RETURN v_nombre;
END $$;

DO $$
DECLARE m date := (date_trunc('month', now() AT TIME ZONE 'UTC') - interval '1 month')::date;
BEGIN
  FOR i IN 0..15 LOOP                                    -- mes anterior + 15 meses por delante
    PERFORM sistema.crear_particion_auditoria((m + make_interval(months => i))::date);
  END LOOP;
END $$;

CREATE TABLE sistema.idempotencia (
  negocio_id  uuid NOT NULL,
  clave       text NOT NULL,
  endpoint    text NOT NULL,
  hash_cuerpo bytea NOT NULL,
  estado_http smallint,
  respuesta   jsonb,
  creado_en   timestamptz NOT NULL DEFAULT now(),
  expira_en   timestamptz NOT NULL,
  PRIMARY KEY (negocio_id, clave)
);
CREATE INDEX idx_idempotencia_expira ON sistema.idempotencia (expira_en);

CREATE TABLE sistema.trabajos (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  negocio_id    uuid,
  tipo          text NOT NULL,
  payload       jsonb NOT NULL DEFAULT '{}',
  estado        text NOT NULL DEFAULT 'pendiente' CHECK (estado IN ('pendiente','en_curso','hecho','fallido')),
  intentos      smallint NOT NULL DEFAULT 0,
  ejecutar_en   timestamptz NOT NULL DEFAULT now(),
  bloqueado_por text,
  ultimo_error  text,
  creado_en     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_trabajos_pendientes ON sistema.trabajos (ejecutar_en) WHERE estado = 'pendiente';

-- Toma de trabajos entre negocios (el worker aún no ha fijado app.negocio_id): SECURITY DEFINER.
-- Cada trabajo trae su negocio_id; el worker lo fija con SET LOCAL antes de actuar.
CREATE FUNCTION sistema.tomar_trabajos(p_worker text, p_limite integer DEFAULT 10)
RETURNS SETOF sistema.trabajos
LANGUAGE sql SECURITY DEFINER SET search_path = sistema, pg_temp AS $$
  UPDATE sistema.trabajos t
     SET estado = 'en_curso', bloqueado_por = p_worker, intentos = t.intentos + 1
   WHERE t.id IN (SELECT id FROM sistema.trabajos
                   WHERE estado = 'pendiente' AND ejecutar_en <= now()
                   ORDER BY ejecutar_en FOR UPDATE SKIP LOCKED LIMIT p_limite)
  RETURNING t.*
$$;

CREATE FUNCTION sistema.finalizar_trabajo(p_id bigint, p_exito boolean, p_error text DEFAULT NULL,
                                          p_reintentar_en timestamptz DEFAULT NULL)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = sistema, pg_temp AS $$
  UPDATE sistema.trabajos
     SET estado = CASE WHEN p_exito THEN 'hecho'
                       WHEN p_reintentar_en IS NOT NULL THEN 'pendiente' ELSE 'fallido' END,
         ultimo_error = p_error,
         ejecutar_en = COALESCE(p_reintentar_en, ejecutar_en),
         bloqueado_por = NULL
   WHERE id = p_id
$$;

-- Retención (sección 15.12): idempotencia 7 días, trabajos terminados 30 días.
CREATE FUNCTION sistema.limpiar_caducados() RETURNS TABLE (idempotencia_borradas bigint, trabajos_borrados bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = sistema, pg_temp AS $$
DECLARE a bigint; b bigint;
BEGIN
  DELETE FROM sistema.idempotencia WHERE expira_en < now();                      GET DIAGNOSTICS a = ROW_COUNT;
  DELETE FROM sistema.trabajos WHERE estado IN ('hecho','fallido') AND creado_en < now() - interval '30 days';
  GET DIAGNOSTICS b = ROW_COUNT;
  RETURN QUERY SELECT a, b;
END $$;

CREATE TABLE sistema.eventos_pago (                    -- webhooks de la pasarela (solo los escribe ese servicio)
  proveedor    text NOT NULL,
  evento_id    text NOT NULL,
  payload      jsonb NOT NULL,
  procesado_en timestamptz,
  PRIMARY KEY (proveedor, evento_id)
);

-- Conflictos de sincronización por versión (Guía SYN-003; reemplaza los conflictos de CouchDB)
CREATE TABLE sistema.conflictos_sync (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id       uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  entidad          text NOT NULL,
  entidad_id       uuid NOT NULL,
  version_cliente  integer NOT NULL,
  version_servidor integer NOT NULL,
  documento        jsonb NOT NULL,                      -- lo que el cliente intentó aplicar
  motivo           text NOT NULL,
  estado           text NOT NULL DEFAULT 'pendiente' CHECK (estado IN ('pendiente','resuelto','descartado')),
  creado_en        timestamptz NOT NULL DEFAULT now(),
  resuelto_en      timestamptz,
  CONSTRAINT resuelto_con_fecha CHECK (estado = 'pendiente' OR resuelto_en IS NOT NULL)
);
CREATE INDEX idx_conflictos_pendientes ON sistema.conflictos_sync (negocio_id, creado_en) WHERE estado = 'pendiente';

-- Exportaciones grandes (Guía REP-006; usa trabajos)
CREATE TABLE sistema.exportaciones (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id  uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  tipo        text NOT NULL,
  parametros  jsonb NOT NULL DEFAULT '{}',
  estado      text NOT NULL DEFAULT 'pendiente' CHECK (estado IN ('pendiente','en_curso','listo','fallido')),
  archivo_ref text,                                      -- referencia al almacenamiento de objetos
  creado_por  uuid,
  creado_en   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT archivo_si_listo CHECK (estado <> 'listo' OR archivo_ref IS NOT NULL)
);
CREATE INDEX idx_exportaciones_negocio ON sistema.exportaciones (negocio_id, creado_en DESC);

-- Registro de entrega de correos/avisos (Guía COB-006). negocio_id puede ser NULL (p. ej. recuperar clave)
CREATE TABLE sistema.notificaciones_enviadas (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id          uuid REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  usuario_id          uuid REFERENCES identidad.usuarios(id) ON DELETE SET NULL,
  plantilla           text NOT NULL,        -- bienvenida, verificacion, invitacion, recuperacion, recordatorio_fiscal, cobro...
  canal               text NOT NULL DEFAULT 'correo' CHECK (canal IN ('correo','push')),
  destinatario        citext NOT NULL,
  estado              text NOT NULL DEFAULT 'pendiente' CHECK (estado IN ('pendiente','enviada','fallida')),
  proveedor_mensaje_id text,
  intentos            smallint NOT NULL DEFAULT 0,
  ultimo_error        text,
  creado_en           timestamptz NOT NULL DEFAULT now(),
  enviada_en          timestamptz
);
CREATE INDEX idx_notif_negocio ON sistema.notificaciones_enviadas (negocio_id, creado_en DESC);

-- Metadatos de adjuntos (los archivos van al almacenamiento de objetos, no a la base). COMPLEMENTARIA:
-- permite medir el límite almacenamiento_mb de cada plan.
CREATE TABLE sistema.adjuntos (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  negocio_id         uuid NOT NULL REFERENCES identidad.negocios(id) ON DELETE CASCADE,
  entidad            text NOT NULL,                      -- 'ventas.documentos', 'compras.documentos'...
  entidad_id         uuid NOT NULL,
  nombre_archivo     text NOT NULL CHECK (length(btrim(nombre_archivo)) > 0),
  tipo_mime          text NOT NULL,
  tamano_bytes       bigint NOT NULL CHECK (tamano_bytes > 0),
  almacenamiento_ref text NOT NULL,
  sha256             bytea,
  creado_por         uuid NOT NULL,
  creado_en          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_adjuntos_entidad ON sistema.adjuntos (negocio_id, entidad, entidad_id);

-- =====================================================================================
-- 0010 · AISLAMIENTO POR FILAS (RLS) Y PERMISOS
-- =====================================================================================
-- Toda tabla con columna negocio_id recibe la MISMA política, de modo que una tabla nueva sin
-- política sea imposible de olvidar (la función verificar_rls() de abajo lo vigila).
-- Si app.negocio_id no está definido, negocio_actual() es NULL y la consulta devuelve 0 filas.
DO $$
DECLARE t record;
BEGIN
  FOR t IN
    SELECT n.nspname AS esq, c.relname AS tab
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'negocio_id' AND NOT a.attisdropped
    WHERE c.relkind IN ('r','p') AND NOT c.relispartition
      AND n.nspname IN ('identidad','planes','catalogo','inventario','ventas','compras','fiscal','facturacion','sistema')
      AND NOT (n.nspname = 'sistema' AND c.relname IN ('auditoria','trabajos','notificaciones_enviadas'))
  LOOP
    EXECUTE format('ALTER TABLE %I.%I ENABLE ROW LEVEL SECURITY', t.esq, t.tab);
    EXECUTE format('ALTER TABLE %I.%I FORCE ROW LEVEL SECURITY',  t.esq, t.tab);
    EXECUTE format('CREATE POLICY aislamiento ON %I.%I
                      USING (negocio_id = (SELECT sistema.negocio_actual()))
                      WITH CHECK (negocio_id = (SELECT sistema.negocio_actual()))', t.esq, t.tab);
  END LOOP;
END $$;

-- Tablas donde negocio_id puede ser NULL (eventos de plataforma): se pueden ESCRIBIR filas de
-- plataforma, pero un negocio solo LEE las suyas. (No usar INSERT ... RETURNING con negocio_id NULL.)
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['sistema.auditoria','sistema.trabajos','sistema.notificaciones_enviadas'] LOOP
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY',  t);
    EXECUTE format('CREATE POLICY aislamiento ON %s
                      USING (negocio_id = (SELECT sistema.negocio_actual()))
                      WITH CHECK (negocio_id IS NULL OR negocio_id = (SELECT sistema.negocio_actual()))', t);
  END LOOP;
END $$;

-- La tabla negocios se identifica por id, no por negocio_id.
-- Para crear un negocio nuevo: generar el uuid, SET LOCAL app.negocio_id = <ese uuid>, y luego INSERT.
ALTER TABLE identidad.negocios ENABLE ROW LEVEL SECURITY;
ALTER TABLE identidad.negocios FORCE ROW LEVEL SECURITY;
CREATE POLICY aislamiento ON identidad.negocios
  USING (id = (SELECT sistema.negocio_actual()))
  WITH CHECK (id = (SELECT sistema.negocio_actual()));

-- Vigilante: lista toda tabla con negocio_id que NO tenga RLS activa y forzada
CREATE FUNCTION sistema.verificar_rls() RETURNS TABLE (esquema text, tabla text)
LANGUAGE sql STABLE AS $$
  SELECT n.nspname::text, c.relname::text
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'negocio_id' AND NOT a.attisdropped
  WHERE c.relkind IN ('r','p') AND NOT c.relispartition
    AND n.nspname IN ('identidad','planes','catalogo','inventario','ventas','compras','fiscal','facturacion','sistema')
    AND NOT (c.relrowsecurity AND c.relforcerowsecurity)
$$;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM sistema.verificar_rls()) THEN
    RAISE EXCEPTION 'Hay tablas con negocio_id sin RLS: %',
      (SELECT string_agg(esquema || '.' || tabla, ', ') FROM sistema.verificar_rls());
  END IF;
END $$;

-- ------------------------------- PERMISOS MÍNIMOS ---------------------------------
-- konta_app: API y worker. Sin BYPASSRLS.
GRANT USAGE ON SCHEMA identidad, planes, catalogo, inventario, ventas, compras, fiscal, facturacion, sistema
  TO konta_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA
  identidad, planes, catalogo, inventario, ventas, compras, fiscal, facturacion, sistema TO konta_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA sistema TO konta_app;

REVOKE UPDATE, DELETE ON sistema.auditoria, inventario.movimientos FROM konta_app;     -- solo inserción
REVOKE INSERT, UPDATE, DELETE ON                                                         -- los administran
  fiscal.reglas_fiscales, fiscal.tipos_documento, fiscal.feriados,                       -- konta_fiscal /
  planes.planes, planes.plan_funciones, planes.plan_limites,                             -- las migraciones
  identidad.roles, identidad.permisos, identidad.rol_permisos
FROM konta_app;

-- usuarios es global (sin RLS): permisos por columna; la API nunca lee password_hash directamente,
-- lo obtiene con identidad.buscar_usuario_por_email().
REVOKE ALL ON identidad.usuarios FROM konta_app;
GRANT SELECT (id, email, nombre, email_verificado_en, activo, intentos_fallidos, bloqueado_hasta,
              es_staff, creado_en, actualizado_en) ON identidad.usuarios TO konta_app;
GRANT INSERT (id, email, password_hash, nombre, email_verificado_en) ON identidad.usuarios TO konta_app;
GRANT UPDATE (password_hash, nombre, email_verificado_en, activo, intentos_fallidos, bloqueado_hasta)
  ON identidad.usuarios TO konta_app;

-- Las particiones de auditoría solo se usan a través de la tabla padre
DO $$
DECLARE p record;
BEGIN
  FOR p IN SELECT i.inhrelid::regclass AS rel FROM pg_inherits i WHERE i.inhparent = 'sistema.auditoria'::regclass
  LOOP
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC, konta_app, konta_soporte, konta_fiscal', p.rel);
  END LOOP;
END $$;

-- Funciones SECURITY DEFINER: solo konta_app
REVOKE ALL ON FUNCTION
  identidad.buscar_usuario_por_email(citext), identidad.sesion_por_refresh(bytea),
  identidad.negocios_de_usuario(uuid),
  sistema.tomar_trabajos(text, integer), sistema.finalizar_trabajo(bigint, boolean, text, timestamptz),
  sistema.limpiar_caducados(), sistema.crear_particion_auditoria(date)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  identidad.buscar_usuario_por_email(citext), identidad.sesion_por_refresh(bytea),
  identidad.negocios_de_usuario(uuid),
  sistema.tomar_trabajos(text, integer), sistema.finalizar_trabajo(bigint, boolean, text, timestamptz),
  sistema.limpiar_caducados(), sistema.crear_particion_auditoria(date)
TO konta_app;

-- konta_soporte: solo lectura controlada (RLS sigue aplicando: debe fijar app.negocio_id con ticket
-- y registrar el acceso en sistema.auditoria). Sin secretos ni hashes.
GRANT USAGE ON SCHEMA identidad, planes, catalogo, inventario, ventas, compras, fiscal, facturacion, sistema
  TO konta_soporte;
GRANT SELECT ON ALL TABLES IN SCHEMA
  identidad, planes, catalogo, inventario, ventas, compras, fiscal, facturacion, sistema TO konta_soporte;
REVOKE SELECT ON facturacion.credenciales_dte, identidad.sesiones_dispositivo, identidad.invitaciones,
                 identidad.tokens_un_uso, identidad.claves_api, identidad.usuarios FROM konta_soporte;
GRANT SELECT (id, email, nombre, email_verificado_en, activo, es_staff, creado_en)
  ON identidad.usuarios TO konta_soporte;
GRANT INSERT ON sistema.auditoria TO konta_soporte;

-- konta_fiscal: administra las reglas y catálogos fiscales globales
GRANT USAGE ON SCHEMA fiscal TO konta_fiscal;
GRANT SELECT, INSERT, UPDATE, DELETE ON fiscal.reglas_fiscales, fiscal.tipos_documento, fiscal.feriados
  TO konta_fiscal;

-- Tablas futuras creadas por este rol migrador (revisar caso a caso las de solo inserción)
ALTER DEFAULT PRIVILEGES IN SCHEMA identidad, planes, catalogo, inventario, ventas, compras, fiscal,
  facturacion, sistema GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO konta_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA sistema GRANT USAGE, SELECT ON SEQUENCES TO konta_app;
ALTER ROLE konta_app NOBYPASSRLS;

-- =====================================================================================
-- 0011 · DATOS SEMILLA (referencia; los datos de demostración NO van aquí)
-- =====================================================================================

-- ----- Roles y permisos (matriz RBAC, Plan sección 9.6; validar con usuarios reales) -----
INSERT INTO identidad.roles (codigo, nombre) VALUES
  ('propietario','Propietario'), ('administrador','Administrador'), ('contador','Contador'),
  ('operador','Operador'), ('lectura','Solo lectura');

INSERT INTO identidad.permisos (codigo, descripcion) VALUES
  ('ventas:ver','Ver ventas'), ('compras:ver','Ver compras'), ('inventario:ver','Ver inventario'),
  ('ventas:crear','Crear ventas'), ('ventas:editar','Editar ventas'),
  ('compras:crear','Crear compras'), ('compras:editar','Editar compras'),
  ('documentos:anular','Anular documentos'), ('dte:emitir','Emitir factura electrónica'),
  ('inventario:ajustar','Ajustar inventario'),
  ('catalogo:gestionar','Gestionar catálogo, clientes y proveedores'),
  ('declaraciones:ver','Ver declaraciones'), ('declaraciones:generar','Generar declaraciones'),
  ('usuarios:gestionar','Gestionar usuarios e invitaciones'),
  ('dispositivos:gestionar','Gestionar dispositivos de otros'),
  ('suscripcion:gestionar','Ver y cambiar suscripción y facturación del plan'),
  ('auditoria:ver','Consultar auditoría'), ('datos:exportar','Exportar datos');

INSERT INTO identidad.rol_permisos (rol, permiso)
SELECT r.rol, p.permiso FROM (VALUES
  ('propietario',   ARRAY['ventas:ver','compras:ver','inventario:ver','ventas:crear','ventas:editar','compras:crear','compras:editar','documentos:anular','dte:emitir','inventario:ajustar','catalogo:gestionar','declaraciones:ver','declaraciones:generar','usuarios:gestionar','dispositivos:gestionar','suscripcion:gestionar','auditoria:ver','datos:exportar']),
  ('administrador', ARRAY['ventas:ver','compras:ver','inventario:ver','ventas:crear','ventas:editar','compras:crear','compras:editar','documentos:anular','dte:emitir','inventario:ajustar','catalogo:gestionar','declaraciones:ver','declaraciones:generar','usuarios:gestionar','dispositivos:gestionar','auditoria:ver','datos:exportar']),
  ('contador',      ARRAY['ventas:ver','compras:ver','inventario:ver','ventas:crear','ventas:editar','compras:crear','compras:editar','documentos:anular','dte:emitir','catalogo:gestionar','declaraciones:ver','declaraciones:generar','auditoria:ver','datos:exportar']),
  ('operador',      ARRAY['ventas:ver','compras:ver','inventario:ver','ventas:crear','ventas:editar','compras:crear','compras:editar','dte:emitir','inventario:ajustar','catalogo:gestionar']),
  ('lectura',       ARRAY['ventas:ver','compras:ver','inventario:ver','declaraciones:ver'])
) AS r(rol, permisos), LATERAL unnest(r.permisos) AS p(permiso);

-- ----- Unidades de medida -----
INSERT INTO catalogo.unidades_medida (codigo, nombre) VALUES
  ('UND','Unidad'), ('DOC','Docena'), ('PAQ','Paquete'), ('CAJA','Caja'),
  ('KG','Kilogramo'), ('LB','Libra'), ('G','Gramo'), ('L','Litro'), ('ML','Mililitro'),
  ('M','Metro'), ('CM','Centímetro'), ('M2','Metro cuadrado'), ('HORA','Hora'), ('SERV','Servicio');

-- ----- Tipos de documento. Códigos según el catálogo oficial de DTE [P]: confirmar con Hacienda -----
INSERT INTO fiscal.tipos_documento (codigo, nombre, requiere_receptor_fiscal, es_exportacion) VALUES
  ('01','Factura',                                false, false),
  ('03','Comprobante de crédito fiscal',          true,  false),
  ('05','Nota de crédito',                        true,  false),
  ('06','Nota de débito',                         true,  false),
  ('11','Factura de exportación',                 false, true),
  ('14','Factura de sujeto excluido',             false, false);

-- ----- Feriados [P]: completar y verificar con el calendario oficial de cada año -----
INSERT INTO fiscal.feriados (fecha, nombre) VALUES
  ('2026-12-25','Navidad'),
  ('2027-01-01','Año Nuevo'),
  ('2027-03-25','Jueves Santo'), ('2027-03-26','Viernes Santo'), ('2027-03-27','Sábado Santo'),
  ('2027-05-01','Día del Trabajo'),
  ('2027-09-15','Día de la Independencia'),
  ('2027-11-02','Día de los Difuntos'),
  ('2027-12-25','Navidad');

-- ----- Planes comerciales (Plan sección 16; precios = hipótesis [E] a validar) -----
INSERT INTO planes.planes (codigo, nombre, precio_mensual, precio_anual, vigente_desde) VALUES
  ('basico',   'Básico',            9.99,  99.90, '2027-01-01'),
  ('pro',      'Pro',              24.99, 249.90, '2027-01-01'),
  ('negocio',  'Negocio',          59.99, 599.90, '2027-01-01'),
  ('despacho', 'Despacho contable',99.00, 990.00, '2027-01-01');

-- Límites. valor NULL = ilimitado. blando = se avisa y hay margen de cortesía (solo documentos_mes)
INSERT INTO planes.plan_limites (plan_id, recurso, valor, blando)
SELECT p.id, v.recurso, v.valor, v.blando
FROM planes.planes p
JOIN (VALUES
  ('basico','negocios',1,false),    ('pro','negocios',1,false),    ('negocio','negocios',1,false),    ('despacho','negocios',15,false),
  ('basico','usuarios',1,false),    ('pro','usuarios',3,false),    ('negocio','usuarios',10,false),   ('despacho','usuarios',25,false),
  ('basico','dispositivos',1,false),('pro','dispositivos',3,false),('negocio','dispositivos',8,false),('despacho','dispositivos',20,false),
  ('basico','documentos_mes',100,true),('pro','documentos_mes',1000,true),('negocio','documentos_mes',5000,true),('despacho','documentos_mes',10000,true),
  ('basico','productos',200,false), ('pro','productos',5000,false),('negocio','productos',50000,false),('despacho','productos',50000,false),
  ('basico','bodegas',1,false),     ('pro','bodegas',1,false),     ('negocio','bodegas',5,false),     ('despacho','bodegas',1,false),
  ('basico','almacenamiento_mb',1024,false),('pro','almacenamiento_mb',5120,false),
  ('negocio','almacenamiento_mb',25600,false),('despacho','almacenamiento_mb',51200,false),
  ('basico','auditoria_meses',0,false),('pro','auditoria_meses',3,false),
  ('negocio','auditoria_meses',12,false),('despacho','auditoria_meses',12,false)
) AS v(plan, recurso, valor, blando) ON v.plan = p.codigo;

-- Funciones por plan (sección 16.3). 'exportaciones_csv' = solo CSV; 'exportaciones' = CSV, Excel y PDF.
-- La prueba gratuita de 14 días se modela como suscripción en estado 'prueba' sobre el plan Pro.
INSERT INTO planes.plan_funciones (plan_id, funcion)
SELECT p.id, f.funcion
FROM planes.planes p
JOIN (VALUES
  -- comunes a todos los planes
  ('basico','ventas_compras'),('basico','terceros'),('basico','facturacion_dte'),('basico','impuestos_resumen'),
  ('basico','recordatorios'),('basico','offline'),('basico','reportes_basicos'),('basico','exportaciones_csv'),
  ('pro','ventas_compras'),('pro','terceros'),('pro','facturacion_dte'),('pro','impuestos_resumen'),
  ('pro','recordatorios'),('pro','offline'),('pro','reportes_basicos'),('pro','exportaciones_csv'),
  ('negocio','ventas_compras'),('negocio','terceros'),('negocio','facturacion_dte'),('negocio','impuestos_resumen'),
  ('negocio','recordatorios'),('negocio','offline'),('negocio','reportes_basicos'),('negocio','exportaciones_csv'),
  ('despacho','ventas_compras'),('despacho','terceros'),('despacho','facturacion_dte'),('despacho','impuestos_resumen'),
  ('despacho','recordatorios'),('despacho','offline'),('despacho','reportes_basicos'),('despacho','exportaciones_csv'),
  -- Pro y superiores
  ('pro','inventario'),('pro','reportes_avanzados'),('pro','declaraciones_borrador'),('pro','exportaciones'),('pro','auditoria'),('pro','importacion_masiva'),
  ('negocio','inventario'),('negocio','reportes_avanzados'),('negocio','declaraciones_borrador'),('negocio','exportaciones'),('negocio','auditoria'),('negocio','importacion_masiva'),
  ('despacho','inventario'),('despacho','reportes_avanzados'),('despacho','declaraciones_borrador'),('despacho','exportaciones'),('despacho','auditoria'),('despacho','importacion_masiva'),
  -- solo Negocio
  ('negocio','multi_bodega'),
  -- Negocio y Despacho
  ('negocio','api'),('despacho','api'),
  -- solo Despacho
  ('despacho','multi_negocio')
) AS f(plan, funcion) ON f.plan = p.codigo;

-- ----- Reglas fiscales (copiadas de db/control-x0/db/002_seed_reglas.sql del repositorio).
-- TODAS verificada = false hasta que un contador las contraste con la normativa vigente. -----
INSERT INTO fiscal.reglas_fiscales (id, codigo, version, descripcion, parametros, vigencia_desde, vigencia_hasta, fuente_normativa, verificada) VALUES
  ('regla:iva_general:v1', 'iva_general', 1, 'Tasa general del IVA (Impuesto a la Transferencia de Bienes Muebles y a la Prestacion de Servicios)', '{"tasa": "0.13"}'::jsonb, '1995-07-01', NULL, 'Ley de IVA (El Salvador), art. 54 - VERIFICAR articulo y vigencia', false),
  ('regla:pago_cuenta:v1', 'pago_cuenta', 1, 'Pago a cuenta mensual del impuesto sobre la renta, sobre ingresos brutos del mes', '{"tasa": "0.0175", "base": "ingresos_brutos_mensuales", "redondeo": "half_up_2"}'::jsonb, '2020-01-01', NULL, 'Codigo Tributario, art. 151 - VERIFICAR tasa, excepciones y fecha de vigencia', false),
  ('regla:renta_natural_tramos:v1', 'renta_natural_tramos', 1, 'Tabla progresiva anual de renta, persona natural: impuesto = cuota_fija + tasa * (renta - exceso_sobre)', '{"tramos": [{"desde": "0.01", "hasta": "4064.00", "tasa": "0.00", "cuota_fija": "0.00", "exceso_sobre": "0.00"}, {"desde": "4064.01", "hasta": "9142.86", "tasa": "0.10", "cuota_fija": "212.12", "exceso_sobre": "4064.00"}, {"desde": "9142.87", "hasta": "22857.14", "tasa": "0.20", "cuota_fija": "720.00", "exceso_sobre": "9142.86"}, {"desde": "22857.15", "hasta": null, "tasa": "0.30", "cuota_fija": "3462.86", "exceso_sobre": "22857.14"}]}'::jsonb, '2020-01-01', NULL, 'Ley de Impuesto sobre la Renta, art. 37 - VERIFICAR tramos vigentes', false),
  ('regla:renta_juridica:v1', 'renta_juridica', 1, 'Tasa de renta para persona juridica', '{"tasa_general": "0.30", "tasa_reducida": "0.25", "umbral_ingresos_anuales": "150000.00"}'::jsonb, '2020-01-01', NULL, 'Ley de Impuesto sobre la Renta, art. 41 - VERIFICAR tasas y umbral', false),
  ('regla:plazo_iva_f07:v1', 'plazo_iva_f07', 1, 'Presentacion y pago de IVA mensual', '{"modo": "dias_habiles_mes_siguiente", "dias": 10}'::jsonb, '2020-01-01', NULL, 'Ley de IVA - VERIFICAR plazo y calendario de dias habiles/feriados', false),
  ('regla:plazo_pago_cuenta_f14:v1', 'plazo_pago_cuenta_f14', 1, 'Declaracion y pago del pago a cuenta mensual', '{"modo": "dias_habiles_mes_siguiente", "dias": 10}'::jsonb, '2020-01-01', NULL, 'Codigo Tributario - VERIFICAR plazo', false),
  ('regla:plazo_renta_anual_f11:v1', 'plazo_renta_anual_f11', 1, 'Declaracion anual de renta', '{"modo": "fecha_fija_anual", "mes": 4, "dia": 30}'::jsonb, '2020-01-01', NULL, 'Ley de Impuesto sobre la Renta - VERIFICAR plazo', false),
  ('regla:multa_extemporanea:v1', 'multa_extemporanea', 1, 'PLACEHOLDER: multa estimada por presentacion extemporanea. Completar solo tras verificar la normativa.', '{"estado": "por_definir"}'::jsonb, '2020-01-01', NULL, 'Codigo Tributario - POR DEFINIR (no usar en calculos hasta verificar)', false)
;

-- =====================================================================================
-- FIN: confirmar la transacción
-- =====================================================================================
COMMIT;

-- Después de ejecutar (fuera de este archivo, desde tu gestor de secretos):
--   ALTER ROLE konta_app     PASSWORD '...';
--   ALTER ROLE konta_soporte PASSWORD '...';
--   ALTER ROLE konta_fiscal  PASSWORD '...';
-- Uso desde la API, por transacción:
--   BEGIN;  SET LOCAL app.negocio_id = '<uuid-del-negocio>';  ...consultas...;  COMMIT;
