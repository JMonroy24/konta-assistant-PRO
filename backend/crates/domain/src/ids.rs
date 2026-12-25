//! Identificadores fuertemente tipados del dominio (tarea DAT-006).
//!
//! Envuelven `uuid::Uuid` para impedir en tiempo de compilación que se confunda
//! un identificador de negocio con un período u otro texto arbitrario.

use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::DomainError;

macro_rules! definir_id {
    ($(#[$meta:meta])* $nombre:ident, $etiqueta:literal) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
        #[serde(transparent)]
        pub struct $nombre(Uuid);

        impl $nombre {
            /// Genera un identificador nuevo aleatorio (UUID v4).
            pub fn nuevo() -> Self {
                Self(Uuid::new_v4())
            }

            /// Envuelve un `Uuid` ya validado.
            pub fn from_uuid(uuid: Uuid) -> Self {
                Self(uuid)
            }

            /// Devuelve el `Uuid` subyacente.
            pub fn as_uuid(self) -> Uuid {
                self.0
            }

            /// Parsea y valida un identificador en formato UUID estándar.
            pub fn parse(valor: &str) -> Result<Self, DomainError> {
                let limpio = valor.trim();
                if limpio.is_empty() {
                    return Err(DomainError::ValidacionError(format!(
                        "El identificador de {} no puede estar vacío",
                        $etiqueta
                    )));
                }
                let uuid = Uuid::parse_str(limpio).map_err(|_| {
                    DomainError::ValidacionError(format!(
                        "Identificador de {} inválido '{limpio}': se esperaba un UUID válido",
                        $etiqueta
                    ))
                })?;
                if uuid.is_nil() {
                    return Err(DomainError::ValidacionError(format!(
                        "El identificador de {} no puede ser nulo (00000000-...)",
                        $etiqueta
                    )));
                }
                Ok(Self(uuid))
            }
        }

        impl Default for $nombre {
            fn default() -> Self {
                Self::nuevo()
            }
        }

        impl fmt::Display for $nombre {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                self.0.fmt(f)
            }
        }

        impl FromStr for $nombre {
            type Err = DomainError;

            fn from_str(s: &str) -> Result<Self, Self::Err> {
                Self::parse(s)
            }
        }

        impl From<Uuid> for $nombre {
            fn from(uuid: Uuid) -> Self {
                Self(uuid)
            }
        }
    };
}

definir_id!(
    /// Identificador único de un negocio (inquilino RLS).
    NegocioId,
    "negocio"
);
definir_id!(
    /// Identificador único de un usuario.
    UsuarioId,
    "usuario"
);
definir_id!(
    /// Identificador único de una operación (venta o compra).
    OperacionId,
    "operación"
);
definir_id!(
    /// Identificador único de una factura o DTE.
    FacturaId,
    "factura"
);
definir_id!(
    /// Identificador único de una declaración fiscal.
    DeclaracionId,
    "declaración"
);
definir_id!(
    /// Identificador único de un recordatorio de obligación fiscal.
    RecordatorioId,
    "recordatorio"
);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parsea_uuid_valido_y_preserva_texto() {
        let raw = "11111111-1111-4111-8111-111111111111";
        let id = NegocioId::parse(raw).expect("UUID válido");
        assert_eq!(id.to_string(), raw);
    }

    #[test]
    fn rechaza_vacio_invalido_y_nulo() {
        assert!(NegocioId::parse("   ").is_err());
        assert!(NegocioId::parse("2026-11").is_err());
        assert!(NegocioId::parse("00000000-0000-0000-0000-000000000000").is_err());
    }

    #[test]
    fn serializa_como_cadena_plana() {
        let raw = "22222222-2222-4222-8222-222222222222";
        let id = UsuarioId::parse(raw).expect("UUID válido");
        let json = serde_json::to_string(&id).expect("serialización");
        assert_eq!(json, format!("\"{raw}\""));
        let de_vuelta: UsuarioId = serde_json::from_str(&json).expect("deserialización");
        assert_eq!(de_vuelta, id);
    }
}
