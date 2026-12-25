use thiserror::Error;

/// Errores del núcleo del dominio (tarea ERR-001).
#[derive(Error, Debug)]
pub enum DomainError {
    #[error("Importe inválido: el valor debe ser positivo y numérico")]
    ImporteInvalido,

    #[error("Formato de fecha inválido: {0}")]
    FechaInvalida(String),

    #[error("Regla fiscal no encontrada o fuera de vigencia para el período: {0}")]
    ReglaFiscalNoEncontrada(String),

    #[error("Conflicto en la operación solicitada: {0}")]
    Conflicto(String),

    #[error("Entidad no encontrada: {0}")]
    NotFound(String),

    #[error("Error de validación: {0}")]
    ValidacionError(String),

    #[error("Autenticación requerida o inválida: {0}")]
    NoAutenticado(String),

    #[error("Acceso prohibido: {0}")]
    Prohibido(String),

    #[error("Límite del plan alcanzado para '{recurso}': uso {uso} de {limite}")]
    LimitePlan {
        recurso: String,
        limite: u64,
        uso: u64,
    },

    #[error("Servicio o dependencia temporalmente no disponible: {0}")]
    NoDisponible(String),

    #[error("Error interno de infraestructura: {0}")]
    Infraestructura(String),
}
