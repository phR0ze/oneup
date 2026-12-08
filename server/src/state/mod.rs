pub(crate) mod config;

use sqlx::sqlite::{ SqlitePool, Sqlite };
use sqlx::migrate::{MigrateDatabase, Migrator};
use anyhow::{ anyhow, Result, Context };

use std::sync::Arc;
use qrcode::{render::unicode::Dense1x2, EcLevel, QrCode};
use tokio::sync::Mutex;

use crate::{db, errors, model, security::auth};

// Embed migrations from the `./migrations` directory into the app.
// - Relative to the project root i.e. where `Cargo.toml` is located.
static MIGRATOR: Migrator = sqlx::migrate!();

/// Application state
#[derive(Clone)]
pub(crate) struct State {
  config: model::Config,
  db: SqlitePool,

  // Hash of the one-time setup key while the server has no users yet. Held in memory only, so
  // every restart before setup is done logs a new key. The lock also serializes setup attempts.
  setup_key: Arc<Mutex<Option<String>>>,
}

impl State 
{
  /// Create a new state
  pub(crate) fn new(config: model::Config, db: SqlitePool) -> Self 
  {
    Self { config, db, setup_key: Arc::new(Mutex::new(None)) }
  }

  /// Generate a new one-time setup key, replacing any earlier one, and return it
  pub(crate) async fn start_setup(&self) -> Result<String>
  {
    let key = auth::generate_setup_key()?;
    *self.setup_key.lock().await = Some(auth::hash_secret(&auth::normalize_code(&key)));
    Ok(key)
  }

  /// Whether the server still waits for its first account to be created with the setup key
  pub(crate) async fn setup_required(&self) -> bool
  {
    self.setup_key.lock().await.is_some()
  }

  /// The setup key's hash, locked so only one setup attempt runs at a time
  pub(crate) fn setup_key(&self) -> &Mutex<Option<String>>
  {
    &self.setup_key
  }

  /// Get the ip from the config
  pub(crate) fn ip(&self) -> String 
  {
    self.config.ip.clone()
  }

  /// Get the port from the config
  pub(crate) fn port(&self) -> u16 
  {
    self.config.port
  }

  /// Get the log level
  pub(crate) fn log_level(&self) -> log::LevelFilter 
  {
    self.config.rust_log.clone()
  }

  /// Get a reference to the database connection pool
  pub(crate) fn db(&self) -> &SqlitePool 
  {
    &self.db
  }

  /// Get a reference to the configuration
  pub(crate) fn config(&self) -> &model::Config 
  {
    &self.config
  }

  /// Close the database connection pool
  /// This ensures WAL checkpoint and proper cleanup
  pub(crate) async fn close_db(&self) -> Result<()>
  {
    log::info!("Closing database connection pool...");
    self.db.close().await;
    log::info!("Database connection pool closed successfully");
    Ok(())
  }
}

/// Initialize state
///  
/// - Load configuration
/// - Connect to the database
/// - With no users yet, log a one-time setup key for creating the first (admin) account
pub(crate) async fn init(config: model::Config) -> Result<State> 
{
  let db = open(&config.database_url).await?;
  let state = State::new(config, db);

  if !state.config().auth_required {
    log::warn!("================================================================");
    log::warn!("AUTH_REQUIRED is off: anyone who can reach this server can read");
    log::warn!("every user, and add, edit or delete any points and rewards.");
    log::warn!("Unset AUTH_REQUIRED or set it to true unless that's intended.");
    log::warn!("================================================================");
  }

  if !db::user::any(state.db()).await? {
    let key = state.start_setup().await?;
    log::info!("================================================================");
    log::info!("No accounts yet: set up this server from the app with this key");
    log::info!("    setup key: {key}");
    log::info!("Type it in, or scan this QR code in the app's setup screen:");
    for line in terminal_qr(&setup_uri(&key))? {
      log::info!("    {line}");
    }
    log::info!("It creates the admin account and pairs the device it's entered on.");
    log::info!("It works once; restarting before setup is done logs a new one.");
    log::info!("================================================================");
  }

  Ok(state)
}

/// Link the app reads a setup key from, matching its `oneup://pair?...` pairing QR codes
pub(crate) fn setup_uri(key: &str) -> String
{
  format!("oneup://setup?key={key}")
}

/// Render a link as a QR code for the terminal, two modules per character. Light modules are drawn
/// as blocks, so it reads correctly on the usual dark terminal background.
pub(crate) fn terminal_qr(text: &str) -> Result<Vec<String>>
{
  let code = QrCode::with_error_correction_level(text.as_bytes(), EcLevel::L)
    .map_err(|e| anyhow!("rendering the QR code: {e}"))?;
  let image = code.render::<Dense1x2>()
    .dark_color(Dense1x2::Light)
    .light_color(Dense1x2::Dark)
    .quiet_zone(true)
    .build();
  Ok(image.lines().map(str::to_string).collect())
}

/// Create a user with the admin role and the given password
///
/// - Removes the user again if any step after creating it fails
pub(crate) async fn create_admin(db: &SqlitePool, username: &str, email: &str, password: &str)
  -> errors::Result<i64>
{
  let id = db::user::insert(db, username, email).await?;
  let result: errors::Result<()> = async {
    let creds = auth::hash_password(password).await?;
    db::password::insert(db, id, &creds.salt, &creds.hash).await?;
    let role = db::role::fetch_by_name(db, auth::ADMIN_ROLE).await?;
    db::user::assign_roles(db, id, vec![role.id]).await
  }.await;
  if let Err(e) = result {
    let _ = db::user::delete_by_id(db, id).await;
    return Err(e);
  }
  Ok(id)
}

/// Connect to the database and apply any pending migrations
pub(crate) async fn open(db_url: &str) -> Result<SqlitePool>
{
  let db = connect(db_url).await?;

  // Run migrations automatically to ensure the database is up to date
  MIGRATOR.run(&db).await.with_context(|| "Error migrating database")?;
  log::info!("Database migrated successfully");
  Ok(db)
}

/// Username and password of the admin account test states start with
#[cfg(test)]
pub(crate) const TEST_ADMIN_USERNAME: &str = "admin";
#[cfg(test)]
pub(crate) const TEST_ADMIN_PASSWORD: &str = "admin";

/// Create a new instance that is useful for testing.
/// Sqlite in-memory databases are unique for each connection. This means it is safe
/// to call this function at the beginning of each test and each in memory db instance
/// will be unique and isolated i.e. no concurrency issues.
#[cfg(test)]
pub(crate) async fn test() -> std::sync::Arc::<State> 
{
  test_with(model::Config::test()).await
}

// Test state with the test admin account already set up
#[cfg(test)]
async fn test_with(config: model::Config) -> std::sync::Arc::<State>
{
  let db = open(&config.database_url).await.unwrap();
  create_admin(&db, TEST_ADMIN_USERNAME, "admin@oneup.local", TEST_ADMIN_PASSWORD).await.unwrap();
  std::sync::Arc::new(State::new(config, db))
}

/// Test state for a new server: no users yet, waiting for setup with the returned key
#[cfg(test)]
pub(crate) async fn test_new_server(config: model::Config) -> (std::sync::Arc::<State>, String)
{
  let state = State::new(config.clone(), open(&config.database_url).await.unwrap());
  let key = state.start_setup().await.unwrap();
  (std::sync::Arc::new(state), key)
}

/// The current time at the millisecond precision SQLite stores timestamps with, so tests can
/// compare it against `created_at` values
#[cfg(test)]
pub(crate) fn now_ms() -> chrono::DateTime<chrono::Local>
{
  use chrono::DurationRound;
  chrono::Local::now().duration_trunc(chrono::Duration::milliseconds(1)).unwrap()
}

/// Same as `test` but with `AUTH_REQUIRED` turned on
#[cfg(test)]
pub(crate) async fn test_auth_required() -> std::sync::Arc::<State>
{
  test_with(model::Config { auth_required: true, ..model::Config::test() }).await
}

/// Connect to the given DB
/// 
/// - Creates a new SQLite database if needed
/// - Returns a connection pool
async fn connect(db_url: &str) -> Result<SqlitePool> 
{
  // Create the database if it doesn't exist
  if !Sqlite::database_exists(db_url).await
    .with_context(|| format!("checking if database exists: {}", db_url))? 
  {
    log::info!("Creating database at {}", db_url);
    Sqlite::create_database(db_url).await
      .with_context(|| format!("creating database: {}", db_url))?;
  }

  // Open the database connection
  match SqlitePool::connect(db_url).await {
    Ok(pool) => {
      log::info!("Database connection pool created successfully");
      return Ok(pool);
    },
    Err(e) => Err(anyhow!("initial database connection: {}", e)),
  }
}

#[cfg(test)]
mod tests 
{
  use super::*;

  #[tokio::test]
  async fn test_load() 
  {
    let config = model::Config::test();
    let state = init(config).await.expect("can't load state");

    // A new server has no accounts, only a setup key
    let users = sqlx::query_scalar::<_, i32>(r#"SELECT COUNT(*) FROM user"#)
      .fetch_one(state.db()).await.expect("can't query users");
    assert_eq!(users, 0);
    assert!(state.setup_required().await);
  }

  #[test]
  fn test_setup_qr()
  {
    let key = "P4PE-AXN9-59VJ-5TD7-DCZX-DJM0";
    assert_eq!(setup_uri(key), "oneup://setup?key=P4PE-AXN9-59VJ-5TD7-DCZX-DJM0");

    // Version 3 (29 modules) plus a 4 module quiet zone on each side, two rows per line
    let lines = terminal_qr(&setup_uri(key)).unwrap();
    assert_eq!(lines.len(), (29 + 8 + 1) / 2);
    assert!(lines.iter().all(|l| l.chars().count() == 29 + 8));
  }

  #[tokio::test]
  async fn test_create_admin_removes_user_on_failure()
  {
    let state = test().await;
    let id = create_admin(state.db(), "admin2", "admin2@oneup.local", "password123").await.unwrap();
    let roles = db::user::roles(state.db(), id).await.unwrap();
    assert_eq!(roles.iter().map(|r| r.name.as_str()).collect::<Vec<_>>(), vec![auth::ADMIN_ROLE]);

    // Without the admin role the last step fails after the user was inserted, which must be undone
    // (the built-in role is protected, so drop that protection first)
    sqlx::query("DROP TRIGGER protect_builtin_role_delete").execute(state.db()).await.unwrap();
    sqlx::query("DELETE FROM role WHERE name = ?").bind(auth::ADMIN_ROLE).execute(state.db()).await.unwrap();
    assert!(create_admin(state.db(), "admin3", "admin3@oneup.local", "password123").await.is_err());
    assert!(db::user::fetch_by_handle(state.db(), "admin3").await.is_err());
  }

  #[tokio::test]
  async fn test_connect() 
  {
    connect("sqlite::memory:").await.expect("can't connect to db");
  }
}