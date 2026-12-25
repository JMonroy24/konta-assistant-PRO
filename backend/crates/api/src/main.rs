mod config;
mod error;
mod handlers;
mod telemetry;

use axum::{
    http::{header, HeaderValue, Method},
    middleware,
    routing::{get, post},
    Router,
};
use config::Config;
use handlers::*;
use infrastructure::{CouchDbRepository, MockHaciendaClient};
use std::{net::SocketAddr, sync::Arc};
use telemetry::telemetry_middleware;
use tower_http::cors::{AllowOrigin, CorsLayer};
use tracing::info;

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

    info!("Entorno de ejecución: {:?}", config.entorno);

    // Variables transicionales de CouchDB (ver `ConfigCouchDb`); se retiran con DAT-009 e IDN-007.
    let mock_hacienda_url = config
        .mock_hacienda_url
        .clone()
        .ok_or("MOCK_HACIENDA_URL es obligatoria mientras el simulador esté activo")?;

    info!(
        "Conectando a CouchDB local ({}) en base negocio_{}",
        config.couchdb.url_local, config.couchdb.negocio_id
    );

    let negocio_id = domain::NegocioId::parse(&config.couchdb.negocio_id).unwrap_or_else(|_| {
        // Transicional para identificadores no-UUID de CouchDB (ej. "demo"); se retira en DAT-009/IDN-007.
        domain::NegocioId::from_uuid(uuid::Uuid::new_v5(
            &uuid::Uuid::NAMESPACE_OID,
            config.couchdb.negocio_id.as_bytes(),
        ))
    });

    let state = AppState {
        couchdb: Arc::new(CouchDbRepository::new(
            config.couchdb.url_con_credenciales(),
        )),
        hacienda: Arc::new(MockHaciendaClient::new(mock_hacienda_url)),
        negocio_id,
    };

    let origenes = config
        .cors_origenes
        .iter()
        .map(|o| {
            o.parse::<HeaderValue>()
                .map_err(|e| format!("Origen CORS inválido '{o}': {e}"))
        })
        .collect::<Result<Vec<_>, _>>()?;

    let cors = CorsLayer::new()
        .allow_origin(AllowOrigin::list(origenes))
        .allow_methods([Method::GET, Method::POST, Method::OPTIONS])
        .allow_headers([header::CONTENT_TYPE, header::AUTHORIZATION]);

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
        .layer(cors)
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
