//! Códigos estables de reglas fiscales (`fiscal.reglas_fiscales.codigo`).

pub const CODIGO_IVA_GENERAL: &str = "iva_general";
pub const CODIGO_PAGO_CUENTA: &str = "pago_cuenta";
pub const CODIGO_RENTA_NATURAL_TRAMOS: &str = "renta_natural_tramos";
pub const CODIGO_RENTA_JURIDICA: &str = "renta_juridica";
pub const CODIGO_PLAZO_IVA_F07: &str = "plazo_iva_f07";
pub const CODIGO_PLAZO_PAGO_CUENTA_F14: &str = "plazo_pago_cuenta_f14";
pub const CODIGO_PLAZO_RENTA_ANUAL_F11: &str = "plazo_renta_anual_f11";
pub const CODIGO_MULTA_EXTEMPORANEA: &str = "multa_extemporanea";

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn ocho_codigos_canonicos_sin_duplicados() {
        let codigos = [
            CODIGO_IVA_GENERAL,
            CODIGO_PAGO_CUENTA,
            CODIGO_RENTA_NATURAL_TRAMOS,
            CODIGO_RENTA_JURIDICA,
            CODIGO_PLAZO_IVA_F07,
            CODIGO_PLAZO_PAGO_CUENTA_F14,
            CODIGO_PLAZO_RENTA_ANUAL_F11,
            CODIGO_MULTA_EXTEMPORANEA,
        ];
        let unicos: HashSet<&str> = codigos.iter().copied().collect();
        assert_eq!(unicos.len(), 8);
        assert_eq!(
            codigos,
            [
                "iva_general",
                "pago_cuenta",
                "renta_natural_tramos",
                "renta_juridica",
                "plazo_iva_f07",
                "plazo_pago_cuenta_f14",
                "plazo_renta_anual_f11",
                "multa_extemporanea",
            ]
        );
    }
}
