//! Casos de uso de la aplicación.
//!
//! Todos reciben sus dependencias como `Arc<dyn Puerto>`, de modo que la
//! infraestructura real y los dobles de prueba son intercambiables.

mod declaraciones;
mod facturas;
mod operaciones;
mod recordatorios;
mod resumen;
mod sincronizacion;

pub use declaraciones::GenerarBorradorDeclaracion;
pub use facturas::EmitirFactura;
pub use operaciones::{ConsultarOperaciones, RegistrarOperacion};
pub use recordatorios::ListarRecordatorios;
pub use resumen::ConsultarResumenImpuestos;
pub use sincronizacion::{
    ContadoresSync, DetectarConflictos, ResumenContadoresSync, SincronizarCola,
};

use chrono::NaiveDate;
use domain::{DomainError, ReglaFiscal};

use crate::ports::ReglaFiscalRepository;

pub(crate) use domain::codigos_regla::{
    CODIGO_IVA_GENERAL, CODIGO_PAGO_CUENTA, CODIGO_PLAZO_IVA_F07, CODIGO_PLAZO_PAGO_CUENTA_F14,
    CODIGO_PLAZO_RENTA_ANUAL_F11,
};

/// Carga las reglas indicadas vigentes en `fecha`, omitiendo las ausentes.
pub(crate) async fn cargar_reglas(
    repo: &dyn ReglaFiscalRepository,
    codigos: &[&str],
    fecha: NaiveDate,
) -> Result<Vec<ReglaFiscal>, DomainError> {
    let mut reglas = Vec::with_capacity(codigos.len());
    for codigo in codigos {
        if let Some(regla) = repo.obtener_regla(codigo, fecha).await? {
            reglas.push(regla);
        }
    }
    Ok(reglas)
}

#[cfg(all(test, feature = "testing"))]
mod tests;
