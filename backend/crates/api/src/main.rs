mod config;
mod handlers;
mod telemetry;

use axum::{
    middleware,
    routing::{get, post},
    Router,
};
use config::Config;
use handlers::*;
use infrastructure::{CouchDbRepository, MockHaciendaClient};
use std::{net::SocketAddr, sync::Arc};
use telemetry::telemetry_middleware;
use tower_http::cors::CorsLayer;
use tracing::info;

fn requerir_env(nombre: &str) -> Result<String, String> {
    let valor =
        std::env::var(nombre).map_err(|_| format!("Falta la variable obligatoria '{nombre}'"))?;
    let limpio = valor.trim();
    if limpio.is_empty() {
        return Err(format!("La variable obligatoria '{nombre}' está vacía"));
    }
    Ok(limpio.to_string())
}

fn build_couchdb_url(raw_url: &str, user: &str, pass: &str) -> String {
    let trimmed = raw_url.trim_end_matches('/');
    if trimmed.contains('@') || user.is_empty() {
        return trimmed.to_string();
    }
    if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("http://{}:{}@{}", user, pass, rest)
    } else if let Some(rest) = trimmed.strip_prefix("https://") {
        format!("https://{}:{}@{}", user, pass, rest)
    } else {
        trimmed.to_string()
    }
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,api=debug".into()),
        )
        .json()
        .init();

    info!("Iniciando Konta Assistant Backend...");

    let config = Config::desde_entorno()?;

    // Variables transicionales mientras concluye la migración completa a PostgreSQL (M01/DAT-003).
    // No existen valores de respaldo inseguros.
    let couch_raw = requerir_env("COUCHDB_LOCAL_URL")?;
    let couch_user = requerir_env("COUCHDB_USER")?;
    let couch_pass = requerir_env("COUCHDB_PASSWORD")?;
    let negocio_id = requerir_env("COUCHDB_NEGOCIO_ID")?;
    let mock_hacienda_url = config
        .mock_hacienda_url
        .clone()
        .ok_or("MOCK_HACIENDA_URL es obligatoria mientras el simulador esté activo")?;

    let couch_url = build_couchdb_url(&couch_raw, &couch_user, &couch_pass);
    info!(
        "Conectando a CouchDB local ({}) en base negocio_{}",
        couch_raw, negocio_id
    );

    let state = AppState {
        couchdb: Arc::new(CouchDbRepository::new(couch_url)),
        hacienda: Arc::new(MockHaciendaClient::new(mock_hacienda_url)),
        negocio_id,
    };

    let app = Router::new()
        // Auth & Roles
        .route("/auth/login", post(login_handler))
        // Ventas y Compras
        .route("/ventas", post(crear_operacion_handler))
        .route("/compras", post(crear_operacion_handler))
        .route("/operaciones", get(listar_operaciones_handler))
        // Facturación Electrónica Simulada
        .route("/facturas", post(emitir_factura_handler))
        // Motor Fiscal
        .route("/impuestos/resumen", get(resumen_impuestos_handler))
        // Declaraciones
        .route(
            "/declaraciones/borrador",
            post(borrador_declaracion_handler),
        )
        // Recordatorios
        .route("/recordatorios", get(recordatorios_handler))
        // Sincronización
        .route("/sync/estado", get(sync_estado_handler))
        // Salud y Telemetría
        .route("/salud", get(salud_handler))
        .route("/metricas", get(metricas_handler))
        .layer(middleware::from_fn(telemetry_middleware))
        .layer(CorsLayer::permissive())
        .with_state(state);

    let raw_addr = format!("0.0.0.0:{}", config.port);
    let addr: SocketAddr = raw_addr
        .parse()
        .map_err(|e| format!("Dirección de bind inválida '{raw_addr}': {e}"))?;

    info!("Servidor escuchando en http://{}", addr);

    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .map_err(|e| format!("Error al enlazar en {addr}: {e}"))?;
    axum::serve(listener, app)
        .await
        .map_err(|e| format!("Error en el servidor HTTP ({addr}): {e}"))?;

    Ok(())
}
