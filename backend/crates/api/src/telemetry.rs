use axum::{
    body::Body,
    http::{header::HeaderName, HeaderValue, Request, Response},
    middleware::Next,
};
use std::time::Instant;
use tracing::info;
use uuid::Uuid;

pub async fn telemetry_middleware(req: Request<Body>, next: Next) -> Response<Body> {
    let start = Instant::now();
    let request_id = Uuid::new_v4().to_string();
    let path = req.uri().path().to_string();
    let method = req.method().to_string();

    info!(
        request_id = %request_id,
        method = %method,
        path = %path,
        "Solicitud HTTP entrante"
    );

    let mut response = next.run(req).await;
    let duration = start.elapsed();
    let status = response.status().as_u16();

    if let Ok(valor) = HeaderValue::from_str(&request_id) {
        response
            .headers_mut()
            .insert(HeaderName::from_static("x-request-id"), valor);
    }

    info!(
        request_id = %request_id,
        status = %status,
        duration_ms = %duration.as_millis(),
        "Respuesta HTTP enviada"
    );

    response
}
