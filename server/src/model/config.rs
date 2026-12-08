use log::LevelFilter;
use serde::Deserialize;

/// Application configuration
#[derive(Deserialize, Debug, Clone)]
pub struct Config {
  pub ip: String,
  pub port: u16,
  pub database_url: String,
  pub web_app_dir: String,
  pub rust_log: LevelFilter,

  /// Require a paired device for every API call except health, setup, login and pairing. On
  /// unless turned off explicitly, since leaving it off opens reads and point/reward edits to anyone.
  #[serde(default = "default_auth_required")]
  pub auth_required: bool,

  /// Comma-separated origins allowed to call the API from another site, `*` for any; empty
  /// allows only the server's own web app
  #[serde(default)]
  pub cors_origins: String,
}

fn default_auth_required() -> bool
{
  true
}

impl Config {

  /// Create a new instance that is useful for testing
  #[cfg(test)]
  pub fn test() -> Self {
    Self {
      ip: "127.0.0.1".to_string(),
      port: 8080,
      database_url: "sqlite::memory:".to_string(),
      web_app_dir: "web".to_string(),
      rust_log: LevelFilter::Off,
      auth_required: false,
      cors_origins: String::new(),
    }
  }
}

#[cfg(test)]
mod tests
{
  use super::*;

  fn vars(extra: &[(&str, &str)]) -> Vec<(String, String)>
  {
    [("IP", "127.0.0.1"), ("PORT", "8080"), ("DATABASE_URL", "sqlite::memory:"),
      ("WEB_APP_DIR", "web"), ("RUST_LOG", "info")].iter().chain(extra)
      .map(|(k, v)| (k.to_string(), v.to_string())).collect()
  }

  #[test]
  fn test_auth_required_defaults_on()
  {
    let config: Config = envy::from_iter(vars(&[])).unwrap();
    assert!(config.auth_required);

    let config: Config = envy::from_iter(vars(&[("AUTH_REQUIRED", "false")])).unwrap();
    assert!(!config.auth_required);
  }
}
