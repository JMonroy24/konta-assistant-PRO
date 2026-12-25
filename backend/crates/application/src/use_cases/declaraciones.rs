use std::sync::Arc;

use domain::{Declaracion, DomainError, EstadoDeclaracion, NegocioId, Periodo, TipoObligacion};

use super::{cargar_reglas, CODIGO_IVA_GENERAL, CODIGO_PAGO_CUENTA};
use crate::ports::{
    CalculadoraFiscalPort, DeclaracionRepository, OperacionRepository, ReglaFiscalRepository,
};

/// Genera el borrador de la declaración de un período.
///
/// Es idempotente por período y tipo de impuesto: si ya existe un borrador,
/// devuelve el existente sin recalcular.
pub struct GenerarBorradorDeclaracion {
    operaciones: Arc<dyn OperacionRepository>,
    reglas: Arc<dyn ReglaFiscalRepository>,
    declaraciones: Arc<dyn DeclaracionRepository>,
    calculadora: Arc<dyn CalculadoraFiscalPort>,
}

impl GenerarBorradorDeclaracion {
    pub fn new(
        operaciones: Arc<dyn OperacionRepository>,
        reglas: Arc<dyn ReglaFiscalRepository>,
        declaraciones: Arc<dyn DeclaracionRepository>,
        calculadora: Arc<dyn CalculadoraFiscalPort>,
    ) -> Self {
        Self {
            operaciones,
            reglas,
            declaraciones,
            calculadora,
        }
    }

    pub async fn ejecutar(
        &self,
        negocio_id: &NegocioId,
        periodo: Periodo,
        obligacion: TipoObligacion,
    ) -> Result<Declaracion, DomainError> {
        let periodo_texto = periodo.to_string();

        if let Some(existente) = self
            .declaraciones
            .obtener_declaracion(negocio_id, periodo, obligacion)
            .await?
        {
            return Ok(existente);
        }

        let (_, fecha_referencia) = periodo.rango_fechas()?;
        let operaciones = self
            .operaciones
            .listar_por_periodo(negocio_id, periodo)
            .await?;
        let reglas = cargar_reglas(
            self.reglas.as_ref(),
            &[CODIGO_IVA_GENERAL, CODIGO_PAGO_CUENTA],
            fecha_referencia,
        )
        .await?;
        let resumen = self
            .calculadora
            .calcular_resumen(periodo, &operaciones, &reglas, None)
            .await?;

        let montos = serde_json::to_value(&resumen).map_err(|error| {
            DomainError::ValidacionError(format!("No se pudo serializar el resumen: {error}"))
        })?;

        let declaracion = Declaracion {
            id: format!(
                "declaracion:{negocio_id}:{periodo_texto}:{}",
                obligacion.as_str()
            ),
            rev: None,
            tipo: "declaracion".into(),
            periodo: periodo_texto,
            obligacion,
            montos,
            estado: EstadoDeclaracion::Borrador,
            fecha_presentacion: None,
        };

        self.declaraciones
            .guardar_declaracion(negocio_id, declaracion)
            .await
    }
}
