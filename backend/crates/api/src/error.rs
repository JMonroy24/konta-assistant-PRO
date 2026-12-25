//! Traducción centralizada de errores de dominio a respuestas HTTP (tarea ERR-001).
//!
//! Prohibido inspeccionar cadenas de error para decidir códigos HTTP.

use axum::{
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use domain::DomainError;
use serde::Serialize;

/// Respuesta de error HTTP en formato Problem Details con código estable.
#[derive(Debug, Serialize)]
struct ProblemDetails<'a> {
    #[serde(rename = "type")]
    tipo: &'a str,
    title: &'a str,
    status: u16,
    detail: String,
    code: &'a str,
    /// Campo de compatibilidad para clientes existentes que leen `error`.
    error: String,
}

/// Error HTTP de la API construido a partir de `DomainError`.
#[derive(Debug)]
pub struct ApiError {
    pub status: StatusCode,
    pub code: &'static str,
    pub title: &'static str,
    pub detail: String,
}

impl ApiError {
    pub fn nuevo(
        status: StatusCode,
        code: &'static str,
        title: &'static str,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            status,
            code,
            title,
            detail: detail.into(),
        }
    }
}

impl From<DomainError> for ApiError {
    fn from(err: DomainError) -> Self {
        let detail = err.to_string();
        match err {
            DomainError::ImporteInvalido => Self::nuevo(
                StatusCode::UNPROCESSABLE_ENTITY,
                "importe_invalido",
                "Importe inválido",
                detail,
            ),
            DomainError::FechaInvalida(_) => Self::nuevo(
                StatusCode::BAD_REQUEST,
                "fecha_invalida",
                "Fecha o período inválido",
                detail,
            ),
            DomainError::ValidacionError(_) => Self::nuevo(
                StatusCode::UNPROCESSABLE_ENTITY,
                "validacion_error",
                "Error de validación",
                detail,
            ),
            DomainError::NoAutenticado(_) => Self::nuevo(
                StatusCode::UNAUTHORIZED,
                "no_autenticado",
                "Autenticación requerida",
                detail,
            ),
            DomainError::Prohibido(_) => Self::nuevo(
                StatusCode::FORBIDDEN,
                "prohibido",
                "Acceso denegado",
                detail,
            ),
            DomainError::LimitePlan { .. } => Self::nuevo(
                StatusCode::PAYMENT_REQUIRED,
                "limite_plan",
                "Límite del plan alcanzado",
                detail,
            ),
            DomainError::ReglaFiscalNoEncontrada(_) => Self::nuevo(
                StatusCode::NOT_FOUND,
                "regla_fiscal_no_encontrada",
                "Regla fiscal no encontrada",
                detail,
            ),
            DomainError::NotFound(_) => Self::nuevo(
                StatusCode::NOT_FOUND,
                "no_encontrado",
                "Recurso no encontrado",
                detail,
            ),
            DomainError::Conflicto(_) => Self::nuevo(
                StatusCode::CONFLICT,
                "conflicto",
                "Conflicto con el estado actual",
                detail,
            ),
            DomainError::NoDisponible(_) => Self::nuevo(
                StatusCode::SERVICE_UNAVAILABLE,
                "no_disponible",
                "Dependencia temporalmente no disponible",
                detail,
            ),
            DomainError::Infraestructura(_) => Self::nuevo(
                StatusCode::INTERNAL_SERVER_ERROR,
                "error_infraestructura",
                "Error interno del servidor",
                detail,
            ),
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let cuerpo = ProblemDetails {
            tipo: "about:blank",
            title: self.title,
            status: self.status.as_u16(),
            detail: self.detail.clone(),
            code: self.code,
            error: self.detail,
        };
        (self.status, Json(cuerpo)).into_response()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mapea_todas_las_variantes_de_dominio_a_http() {
        let casos = [
            (
                DomainError::ImporteInvalido,
                StatusCode::UNPROCESSABLE_ENTITY,
                "importe_invalido",
            ),
            (
                DomainError::FechaInvalida("2026-13".into()),
                StatusCode::BAD_REQUEST,
                "fecha_invalida",
            ),
            (
                DomainError::ValidacionError("campo".into()),
                StatusCode::UNPROCESSABLE_ENTITY,
                "validacion_error",
            ),
            (
                DomainError::NoAutenticado("token expirado".into()),
                StatusCode::UNAUTHORIZED,
                "no_autenticado",
            ),
            (
                DomainError::Prohibido("sin permiso".into()),
                StatusCode::FORBIDDEN,
                "prohibido",
            ),
            (
                DomainError::LimitePlan {
                    recurso: "documentos".into(),
                    limite: 50,
                    uso: 50,
                },
                StatusCode::PAYMENT_REQUIRED,
                "limite_plan",
            ),
            (
                DomainError::ReglaFiscalNoEncontrada("iva_general".into()),
                StatusCode::NOT_FOUND,
                "regla_fiscal_no_encontrada",
            ),
            (
                DomainError::NotFound("op-1".into()),
                StatusCode::NOT_FOUND,
                "no_encontrado",
            ),
            (
                DomainError::Conflicto("duplicado".into()),
                StatusCode::CONFLICT,
                "conflicto",
            ),
            (
                DomainError::NoDisponible("postgres caído".into()),
                StatusCode::SERVICE_UNAVAILABLE,
                "no_disponible",
            ),
            (
                DomainError::Infraestructura("pool cerrado".into()),
                StatusCode::INTERNAL_SERVER_ERROR,
                "error_infraestructura",
            ),
        ];

        for (err, esperado_status, esperado_code) in casos {
            let api_err = ApiError::from(err);
            assert_eq!(api_err.status, esperado_status);
            assert_eq!(api_err.code, esperado_code);
        }
    }
}
