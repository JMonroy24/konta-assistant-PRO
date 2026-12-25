//! Configuración tipada y validada al arranque del servicio.
//!
//! No existen valores por defecto para secretos ni credenciales.

use std::fmt;
use thiserror::Error;

/// Entorno de ejecución del servicio.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Entorno {
    Desarrollo,
    Staging,
    Produccion,
}

impl Entorno {
    fn parse(valor: &str) -> Result<Self, ConfigError> {
        match valor.trim().to_ascii_lowercase().as_str() {
            "desarrollo" | "development" | "dev" => Ok(Self::Desarrollo),
            "staging" => Ok(Self::Staging),
            "produccion" | "production" | "prod" => Ok(Self::Produccion),
            otro => Err(ConfigError::ValorInvalido {
                variable: "ENTORNO",
                detalle: format!(
                    "valor no reconocido '{otro}'; use 'desarrollo', 'staging' o 'produccion'"
                ),
            }),
        }
    }

    pub fn es_desarrollo(self) -> bool {
        matches!(self, Self::Desarrollo)
    }
}

/// Errores de carga y validación de configuración.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum ConfigError {
    #[error("Falta la variable de entorno obligatoria '{variable}'")]
    VariableFaltante { variable: &'static str },

    #[error("La variable de entorno '{variable}' no puede estar vacía")]
    VariableVacia { variable: &'static str },

    #[error("Valor inválido en la variable de entorno '{variable}': {detalle}")]
    ValorInvalido {
        variable: &'static str,
        detalle: String,
    },
}

/// Configuración TRANSICIONAL de CouchDB. Se elimina al retirar CouchDB (DAT-009) y cuando el
/// negocio activo salga del token (IDN-007).
#[derive(Clone, PartialEq, Eq)]
pub struct ConfigCouchDb {
    /// URL base de CouchDB, sin credenciales incrustadas.
    pub url_local: String,
    pub usuario: String,
    pub password: String,
    /// Identificador del negocio: la base se llama `negocio_<id>`.
    pub negocio_id: String,
}

impl ConfigCouchDb {
    /// URL con las credenciales incrustadas (`http://usuario:clave@host`).
    pub fn url_con_credenciales(&self) -> String {
        let limpia = self.url_local.trim_end_matches('/');
        if let Some(resto) = limpia.strip_prefix("http://") {
            format!("http://{}:{}@{}", self.usuario, self.password, resto)
        } else if let Some(resto) = limpia.strip_prefix("https://") {
            format!("https://{}:{}@{}", self.usuario, self.password, resto)
        } else {
            limpia.to_string()
        }
    }
}

impl fmt::Debug for ConfigCouchDb {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ConfigCouchDb")
            .field("url_local", &self.url_local)
            .field("usuario", &self.usuario)
            .field("password", &"***")
            .field("negocio_id", &self.negocio_id)
            .finish()
    }
}

/// Configuración validada de la API.
#[derive(Clone, PartialEq, Eq)]
pub struct Config {
    pub entorno: Entorno,
    pub port: u16,
    /// Cadena de conexión a PostgreSQL 16 usando el rol de aplicación `konta_app` (sin `BYPASSRLS`).
    pub database_url: String,
    /// Claves JWT en formato `kid:secreto` (separadas por comas para rotación).
    pub jwt_claves: String,
    /// Lista blanca de orígenes CORS permitidos.
    pub cors_origenes: Vec<String>,
    /// URL del simulador de Hacienda (obligatoria en desarrollo; no usada en producción).
    pub mock_hacienda_url: Option<String>,
    /// Variables transicionales de CouchDB (ver [ConfigCouchDb]).
    pub couchdb: ConfigCouchDb,
}

impl fmt::Debug for Config {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Config")
            .field("entorno", &self.entorno)
            .field("port", &self.port)
            .field("database_url", &"***")
            .field("jwt_claves", &"***")
            .field("cors_origenes", &self.cors_origenes)
            .field("mock_hacienda_url", &self.mock_hacienda_url)
            .field("couchdb", &self.couchdb)
            .finish()
    }
}

impl Config {
    /// Carga y valida la configuración desde las variables de entorno del proceso.
    pub fn desde_entorno() -> Result<Self, ConfigError> {
        Self::desde_lector(|clave| std::env::var(clave).ok())
    }

    /// Carga y valida la configuración usando un lector inyectable (útil para pruebas deterministas).
    pub fn desde_lector<F>(mut leer: F) -> Result<Self, ConfigError>
    where
        F: FnMut(&str) -> Option<String>,
    {
        let entorno_raw = requerir(&mut leer, "ENTORNO")?;
        let entorno = Entorno::parse(&entorno_raw)?;

        let port = match leer("PORT") {
            None => 8080,
            Some(valor) => {
                let limpio = valor.trim();
                if limpio.is_empty() {
                    return Err(ConfigError::VariableVacia { variable: "PORT" });
                }
                let p: u16 = limpio.parse().map_err(|_| ConfigError::ValorInvalido {
                    variable: "PORT",
                    detalle: format!("'{limpio}' no es un puerto válido (1-65535)"),
                })?;
                if p == 0 {
                    return Err(ConfigError::ValorInvalido {
                        variable: "PORT",
                        detalle: "el puerto debe ser mayor que 0".into(),
                    });
                }
                p
            }
        };

        let database_url = requerir(&mut leer, "DATABASE_URL")?;
        validar_database_url(&database_url)?;

        let jwt_claves = requerir(&mut leer, "JWT_CLAVES")?;
        if jwt_claves.contains("CAMBIAR_ESTO") {
            return Err(ConfigError::ValorInvalido {
                variable: "JWT_CLAVES",
                detalle: "debe reemplazarse el marcador CAMBIAR_ESTO".into(),
            });
        }

        let cors_raw = requerir(&mut leer, "CORS_ORIGENES")?;
        let cors_origenes: Vec<String> = cors_raw
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if cors_origenes.is_empty() {
            return Err(ConfigError::VariableVacia {
                variable: "CORS_ORIGENES",
            });
        }
        for origen in &cors_origenes {
            validar_origen_cors(origen)?;
        }

        let mock_hacienda_url = if entorno.es_desarrollo() {
            Some(requerir(&mut leer, "MOCK_HACIENDA_URL")?)
        } else {
            leer("MOCK_HACIENDA_URL")
                .map(|v| v.trim().to_string())
                .filter(|v| !v.is_empty())
        };

        let couchdb = ConfigCouchDb {
            url_local: requerir(&mut leer, "COUCHDB_LOCAL_URL")?,
            usuario: requerir(&mut leer, "COUCHDB_USER")?,
            password: requerir(&mut leer, "COUCHDB_PASSWORD")?,
            negocio_id: requerir(&mut leer, "COUCHDB_NEGOCIO_ID")?,
        };
        validar_couchdb(&couchdb)?;

        Ok(Self {
            entorno,
            port,
            database_url,
            jwt_claves,
            cors_origenes,
            mock_hacienda_url,
            couchdb,
        })
    }
}

fn requerir<F>(leer: &mut F, variable: &'static str) -> Result<String, ConfigError>
where
    F: FnMut(&str) -> Option<String>,
{
    let valor = leer(variable).ok_or(ConfigError::VariableFaltante { variable })?;
    let limpio = valor.trim();
    if limpio.is_empty() {
        return Err(ConfigError::VariableVacia { variable });
    }
    Ok(limpio.to_string())
}

fn validar_origen_cors(origen: &str) -> Result<(), ConfigError> {
    let anfitrion = origen
        .strip_prefix("http://")
        .or_else(|| origen.strip_prefix("https://"));
    match anfitrion {
        Some(a)
            if !a.is_empty()
                && !a.contains('/')
                && !a.contains('*')
                && !a.contains(char::is_whitespace) =>
        {
            Ok(())
        }
        _ => Err(ConfigError::ValorInvalido {
            variable: "CORS_ORIGENES",
            detalle: format!(
                "origen inválido '{origen}': use http(s)://host[:puerto] sin ruta, sin barra final y sin comodines"
            ),
        }),
    }
}

fn validar_couchdb(couchdb: &ConfigCouchDb) -> Result<(), ConfigError> {
    let resto = couchdb
        .url_local
        .strip_prefix("http://")
        .or_else(|| couchdb.url_local.strip_prefix("https://"));
    match resto {
        Some(r) if !r.is_empty() && !r.contains('@') && !r.contains(char::is_whitespace) => {}
        _ => {
            return Err(ConfigError::ValorInvalido {
                variable: "COUCHDB_LOCAL_URL",
                detalle: "debe ser una URL http:// o https:// sin credenciales incrustadas (use COUCHDB_USER y COUCHDB_PASSWORD)".into(),
            });
        }
    }
    if couchdb.password.contains("CAMBIAR_ESTO") {
        return Err(ConfigError::ValorInvalido {
            variable: "COUCHDB_PASSWORD",
            detalle: "debe reemplazarse el marcador CAMBIAR_ESTO".into(),
        });
    }
    Ok(())
}

fn validar_database_url(url: &str) -> Result<(), ConfigError> {
    let sin_esquema = url
        .strip_prefix("postgres://")
        .or_else(|| url.strip_prefix("postgresql://"))
        .ok_or_else(|| ConfigError::ValorInvalido {
            variable: "DATABASE_URL",
            detalle: "debe comenzar con 'postgres://' o 'postgresql://'".into(),
        })?;

    if let Some((credenciales, _)) = sin_esquema.split_once('@') {
        let usuario = credenciales
            .split_once(':')
            .map(|(u, _)| u)
            .unwrap_or(credenciales);
        if usuario.eq_ignore_ascii_case("postgres") {
            return Err(ConfigError::ValorInvalido {
                variable: "DATABASE_URL",
                detalle: "no se permite conectar con el superusuario 'postgres'; use el rol de aplicación 'konta_app' (FORCE ROW LEVEL SECURITY)".into(),
            });
        }
        if credenciales.contains("CAMBIAR_ESTO") {
            return Err(ConfigError::ValorInvalido {
                variable: "DATABASE_URL",
                detalle: "debe reemplazarse el marcador CAMBIAR_ESTO".into(),
            });
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn mapa_base() -> HashMap<&'static str, &'static str> {
        HashMap::from([
            ("ENTORNO", "desarrollo"),
            ("PORT", "8080"),
            (
                "DATABASE_URL",
                "postgres://konta_app:clave_segura@localhost:5432/konta",
            ),
            ("JWT_CLAVES", "k1:secreto_de_al_menos_32_caracteres_123456"),
            (
                "CORS_ORIGENES",
                "http://localhost:3000,https://app.konta.sv",
            ),
            ("MOCK_HACIENDA_URL", "http://localhost:8081"),
            ("COUCHDB_LOCAL_URL", "http://couchdb-local:5984"),
            ("COUCHDB_USER", "admin"),
            ("COUCHDB_PASSWORD", "clave_couch_segura"),
            ("COUCHDB_NEGOCIO_ID", "demo"),
        ])
    }

    fn leer_de<'a>(
        mapa: &'a HashMap<&'static str, &'static str>,
    ) -> impl FnMut(&str) -> Option<String> + 'a {
        move |clave| mapa.get(clave).map(|v| (*v).to_string())
    }

    #[test]
    fn configuracion_valida_completa() {
        let mapa = mapa_base();
        let cfg = Config::desde_lector(leer_de(&mapa)).expect("configuración válida");
        assert_eq!(cfg.entorno, Entorno::Desarrollo);
        assert_eq!(cfg.port, 8080);
        assert_eq!(cfg.cors_origenes.len(), 2);
        assert_eq!(
            cfg.mock_hacienda_url.as_deref(),
            Some("http://localhost:8081")
        );
    }

    #[test]
    fn falla_si_falta_database_url() {
        let mut mapa = mapa_base();
        mapa.remove("DATABASE_URL");
        assert_eq!(
            Config::desde_lector(leer_de(&mapa)),
            Err(ConfigError::VariableFaltante {
                variable: "DATABASE_URL"
            })
        );
    }

    #[test]
    fn falla_si_variable_esta_vacia() {
        let mut mapa = mapa_base();
        mapa.insert("JWT_CLAVES", "   ");
        assert_eq!(
            Config::desde_lector(leer_de(&mapa)),
            Err(ConfigError::VariableVacia {
                variable: "JWT_CLAVES"
            })
        );
    }

    #[test]
    fn rechaza_superusuario_postgres_en_database_url() {
        let mut mapa = mapa_base();
        mapa.insert(
            "DATABASE_URL",
            "postgres://postgres:secreto@localhost:5432/konta",
        );
        let err = Config::desde_lector(leer_de(&mapa)).unwrap_err();
        assert!(matches!(
            err,
            ConfigError::ValorInvalido {
                variable: "DATABASE_URL",
                ..
            }
        ));
    }

    #[test]
    fn rechaza_puerto_invalido() {
        let mut mapa = mapa_base();
        mapa.insert("PORT", "no_es_numero");
        let err = Config::desde_lector(leer_de(&mapa)).unwrap_err();
        assert!(matches!(
            err,
            ConfigError::ValorInvalido {
                variable: "PORT",
                ..
            }
        ));
    }

    #[test]
    fn produccion_no_exige_mock_hacienda_url() {
        let mut mapa = mapa_base();
        mapa.insert("ENTORNO", "produccion");
        mapa.remove("MOCK_HACIENDA_URL");
        let cfg = Config::desde_lector(leer_de(&mapa)).expect("válida en producción");
        assert_eq!(cfg.entorno, Entorno::Produccion);
        assert!(cfg.mock_hacienda_url.is_none());
    }

    #[test]
    fn carga_configuracion_couchdb_transicional() {
        let mapa = mapa_base();
        let cfg = Config::desde_lector(leer_de(&mapa)).expect("configuración válida");
        assert_eq!(cfg.couchdb.url_local, "http://couchdb-local:5984");
        assert_eq!(cfg.couchdb.usuario, "admin");
        assert_eq!(cfg.couchdb.negocio_id, "demo");
    }

    #[test]
    fn falla_si_falta_couchdb_negocio_id() {
        let mut mapa = mapa_base();
        mapa.remove("COUCHDB_NEGOCIO_ID");
        assert_eq!(
            Config::desde_lector(leer_de(&mapa)),
            Err(ConfigError::VariableFaltante {
                variable: "COUCHDB_NEGOCIO_ID"
            })
        );
    }

    #[test]
    fn falla_si_couchdb_password_esta_vacia() {
        let mut mapa = mapa_base();
        mapa.insert("COUCHDB_PASSWORD", "  ");
        assert_eq!(
            Config::desde_lector(leer_de(&mapa)),
            Err(ConfigError::VariableVacia {
                variable: "COUCHDB_PASSWORD"
            })
        );
    }

    #[test]
    fn rechaza_marcador_en_couchdb_password() {
        let mut mapa = mapa_base();
        mapa.insert("COUCHDB_PASSWORD", "CAMBIAR_ESTO");
        let err = Config::desde_lector(leer_de(&mapa)).unwrap_err();
        assert!(matches!(
            err,
            ConfigError::ValorInvalido {
                variable: "COUCHDB_PASSWORD",
                ..
            }
        ));
    }

    #[test]
    fn rechaza_url_couchdb_invalida() {
        for url in [
            "couchdb-local:5984",
            "http://",
            "http://admin:x@couchdb:5984",
        ] {
            let mut mapa = mapa_base();
            mapa.insert("COUCHDB_LOCAL_URL", url);
            let err = Config::desde_lector(leer_de(&mapa)).unwrap_err();
            assert!(matches!(
                err,
                ConfigError::ValorInvalido {
                    variable: "COUCHDB_LOCAL_URL",
                    ..
                }
            ));
        }
    }

    #[test]
    fn url_con_credenciales_inserta_usuario_y_clave() {
        let mut mapa = mapa_base();
        mapa.insert("COUCHDB_LOCAL_URL", "http://couchdb-local:5984/");
        let cfg = Config::desde_lector(leer_de(&mapa)).expect("válida");
        assert_eq!(
            cfg.couchdb.url_con_credenciales(),
            "http://admin:clave_couch_segura@couchdb-local:5984"
        );

        mapa.insert("COUCHDB_LOCAL_URL", "https://couch.konta.sv");
        let cfg_https = Config::desde_lector(leer_de(&mapa)).expect("válida https");
        assert_eq!(
            cfg_https.couchdb.url_con_credenciales(),
            "https://admin:clave_couch_segura@couch.konta.sv"
        );
    }

    #[test]
    fn rechaza_origenes_cors_invalidos() {
        for origen in [
            "*",
            "http://localhost:3000/",
            "localhost:3000",
            "http://*.konta.sv",
        ] {
            let mut mapa = mapa_base();
            mapa.insert("CORS_ORIGENES", origen);
            let err = Config::desde_lector(leer_de(&mapa)).unwrap_err();
            assert!(matches!(
                err,
                ConfigError::ValorInvalido {
                    variable: "CORS_ORIGENES",
                    ..
                }
            ));
        }
    }

    #[test]
    fn debug_no_expone_secretos() {
        let mapa = mapa_base();
        let cfg = Config::desde_lector(leer_de(&mapa)).expect("válida");
        let debug = format!("{cfg:?}");
        assert!(!debug.contains("clave_segura"));
        assert!(!debug.contains("secreto_de_al_menos_32_caracteres_123456"));
        assert!(!debug.contains("clave_couch_segura"));
        assert!(debug.contains("***"));
    }
}
