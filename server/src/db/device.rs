use axum::http::StatusCode;
// AssertSqlSafe: dynamic SQL here only splices fixed fragments; values are always bound
use sqlx::{AssertSqlSafe, SqlitePool};
use crate::{ errors, model, security::auth };

// Columns of the device table safe to return, i.e. without the token hash
const DEVICE_COLUMNS: &str = "id, name, last_seen_at, created_at, updated_at";

/// How long a pairing code can be used, in seconds
pub const PAIRING_CODE_TTL: i64 = 10 * 60;

/// How many wrong codes may be tried before outstanding pairing codes stop working
pub const PAIRING_MAX_FAILED_ATTEMPTS: i64 = 5;

/// How many past tokens to remember per device for reuse detection
const TOKEN_HISTORY: i64 = 100;

/// Create a one-time pairing code for a device with the given name
///
/// - Clears out used and expired codes first
/// - Only the hash of the code is stored; the code itself is returned once
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***name*** - the name the paired device will get
///
/// #### Returns
/// - ***pairing_code*** - the code and how long it's valid for
pub async fn create_pairing_code(db: &SqlitePool, name: &str) -> errors::Result<model::PairingCode>
{
  let name = validate_name(name)?;

  // Clear out codes that can no longer be used
  let result = sqlx::query(r#"DELETE FROM pairing_code
    WHERE used_at IS NOT NULL OR expires_at <= datetime('subsec') OR failed_attempts >= ?"#)
    .bind(PAIRING_MAX_FAILED_ATTEMPTS).execute(db).await;
  if let Err(e) = result {
    let msg = "Error clearing old pairing codes";
    log::error!("{msg}");
    return Err(errors::Error::from_sqlx(e, msg));
  }

  let code = auth::generate_pairing_code()?;
  let code_hash = auth::hash_secret(&auth::normalize_code(&code));
  let result = sqlx::query(r#"INSERT INTO pairing_code (code_hash, name, expires_at)
    VALUES (?, ?, datetime('subsec', ?))"#)
    .bind(&code_hash).bind(&name).bind(format!("+{PAIRING_CODE_TTL} seconds"))
    .execute(db).await;
  if let Err(e) = result {
    let msg = format!("Error creating pairing code for device '{name}'");
    log::error!("{msg}");
    return Err(errors::Error::from_sqlx(e, &msg));
  }

  Ok(model::PairingCode { code, name, expires_in: PAIRING_CODE_TTL })
}

/// Redeem a pairing code and create the device it was made for
///
/// - The code must be unused, unexpired and not locked by too many failed attempts
/// - A wrong code counts as a failed attempt against every outstanding code, since there's no way
///   to know which one was meant
/// - error unauthorized on a wrong, used or expired code
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***code*** - the pairing code as entered
///
/// #### Returns
/// - ***paired_device*** - the new device and its token, which is never shown again
pub async fn pair(db: &SqlitePool, code: &str) -> errors::Result<model::PairedDevice>
{
  let invalid = || errors::Error::http(StatusCode::UNAUTHORIZED, "Invalid or expired pairing code");
  let code_hash = auth::hash_secret(&auth::normalize_code(code));
  let mut tx = db.begin().await.map_err(|e| errors::Error::from_sqlx(e, "Error starting transaction"))?;

  // Claim the code; only one request can succeed
  let name = sqlx::query_scalar::<_, String>(r#"UPDATE pairing_code SET used_at = datetime('subsec')
    WHERE code_hash = ? AND used_at IS NULL AND expires_at > datetime('subsec') AND failed_attempts < ?
    RETURNING name"#)
    .bind(&code_hash).bind(PAIRING_MAX_FAILED_ATTEMPTS)
    .fetch_optional(&mut *tx).await
    .map_err(|e| errors::Error::from_sqlx(e, "Error redeeming pairing code"))?;

  let Some(name) = name else {
    sqlx::query(r#"UPDATE pairing_code SET failed_attempts = failed_attempts + 1
      WHERE used_at IS NULL AND expires_at > datetime('subsec')"#)
      .execute(&mut *tx).await
      .map_err(|e| errors::Error::from_sqlx(e, "Error recording failed pairing attempt"))?;
    tx.commit().await.map_err(|e| errors::Error::from_sqlx(e, "Error committing transaction"))?;
    log::warn!("Pairing failed: invalid or expired code");
    return Err(invalid());
  };

  finish_pairing(db, tx, &name).await
}

/// Pair a new device without a pairing code, for the device that sets up a new server
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***name*** - the name of the new device
///
/// #### Returns
/// - ***paired_device*** - the new device and its first device token
pub async fn create(db: &SqlitePool, name: &str) -> errors::Result<model::PairedDevice>
{
  let tx = db.begin().await.map_err(|e| errors::Error::from_sqlx(e, "Error starting transaction"))?;
  finish_pairing(db, tx, name).await
}

// Create the device and its first token, then commit
async fn finish_pairing(db: &SqlitePool, mut tx: sqlx::Transaction<'_, sqlx::Sqlite>, name: &str)
  -> errors::Result<model::PairedDevice>
{
  let id = sqlx::query(r#"INSERT INTO device (name) VALUES (?)"#)
    .bind(name).execute(&mut *tx).await
    .map_err(|e| errors::Error::from_sqlx(e, &format!("Error creating device '{name}'")))?
    .last_insert_rowid();
  let token = insert_token(&mut tx, id).await?;
  tx.commit().await.map_err(|e| errors::Error::from_sqlx(e, "Error committing transaction"))?;

  log::info!("Device [{id}, {name}] paired");
  Ok(model::PairedDevice { device_token: Some(token), device: fetch_by_id(db, id).await? })
}

/// Exchange a device token for its replacement, following OAuth refresh token rotation
///
/// - Each token works once; the device gets a new one with every exchange
/// - The token before the newest one is still accepted while the newest one hasn't been used, so a
///   device that lost the response to its last exchange can retry; the unused token is replaced
/// - Any other old token means a copy is in use somewhere else: the device is removed, signing
///   out both copies, and the admin can pair it again
/// - error unauthorized on an unknown or reused token
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***token*** - the device token presented
///
/// #### Returns
/// - ***device*** - the device entry
/// - ***token*** - the device's new token, which replaces the one presented
pub async fn rotate(db: &SqlitePool, token: &str) -> errors::Result<(model::Device, String)>
{
  let unpaired = || errors::Error::http(StatusCode::UNAUTHORIZED, "Device is not paired");
  let hash = auth::hash_secret(token);
  let mut tx = db.begin().await.map_err(|e| errors::Error::from_sqlx(e, "Error starting transaction"))?;

  // Find the token and the device's two newest tokens
  let presented = sqlx::query_as::<_, (i64, i64)>(r#"SELECT id, device_id FROM device_token WHERE token_hash = ?"#)
    .bind(&hash).fetch_optional(&mut *tx).await
    .map_err(|e| errors::Error::from_sqlx(e, "Error looking up device token"))?;
  let Some((token_id, device_id)) = presented else { return Err(unpaired()) };
  let newest = sqlx::query_as::<_, (i64, Option<String>)>(
    r#"SELECT id, used_at FROM device_token WHERE device_id = ? ORDER BY id DESC LIMIT 2"#)
    .bind(device_id).fetch_all(&mut *tx).await
    .map_err(|e| errors::Error::from_sqlx(e, "Error looking up device tokens"))?;

  let is_current = newest.first().is_some_and(|(id, _)| *id == token_id);
  let is_retry = newest.get(1).is_some_and(|(id, _)| *id == token_id)
    && newest.first().is_some_and(|(_, used_at)| used_at.is_none());

  if !is_current && !is_retry {
    sqlx::query(r#"DELETE FROM device WHERE id = ?"#).bind(device_id).execute(&mut *tx).await
      .map_err(|e| errors::Error::from_sqlx(e, "Error removing device"))?;
    tx.commit().await.map_err(|e| errors::Error::from_sqlx(e, "Error committing transaction"))?;
    log::warn!("Device [{device_id}] removed: an old device token was reused");
    return Err(errors::Error::http(StatusCode::UNAUTHORIZED,
      "Device token was reused, so the device was removed for safety"));
  }

  // A retry drops the replacement the device never received
  if is_retry {
    sqlx::query(r#"DELETE FROM device_token WHERE id = ?"#).bind(newest[0].0).execute(&mut *tx).await
      .map_err(|e| errors::Error::from_sqlx(e, "Error replacing device token"))?;
  }
  sqlx::query(r#"UPDATE device_token SET used_at = COALESCE(used_at, datetime('subsec')) WHERE id = ?"#)
    .bind(token_id).execute(&mut *tx).await
    .map_err(|e| errors::Error::from_sqlx(e, "Error updating device token"))?;
  let new_token = insert_token(&mut tx, device_id).await?;
  sqlx::query(r#"UPDATE device SET last_seen_at = datetime('subsec') WHERE id = ?"#)
    .bind(device_id).execute(&mut *tx).await
    .map_err(|e| errors::Error::from_sqlx(e, "Error updating device"))?;
  tx.commit().await.map_err(|e| errors::Error::from_sqlx(e, "Error committing transaction"))?;

  Ok((fetch_by_id(db, device_id).await?, new_token))
}

// Issue a new token for the device, keeping a bounded history of old ones
async fn insert_token(tx: &mut sqlx::Transaction<'_, sqlx::Sqlite>, device_id: i64) -> errors::Result<String>
{
  let token = auth::generate_device_token()?;
  sqlx::query(r#"INSERT INTO device_token (device_id, token_hash) VALUES (?, ?)"#)
    .bind(device_id).bind(auth::hash_secret(&token)).execute(&mut **tx).await
    .map_err(|e| errors::Error::from_sqlx(e, "Error creating device token"))?;
  sqlx::query(r#"DELETE FROM device_token WHERE device_id = ? AND id NOT IN
    (SELECT id FROM device_token WHERE device_id = ? ORDER BY id DESC LIMIT ?)"#)
    .bind(device_id).bind(device_id).bind(TOKEN_HISTORY).execute(&mut **tx).await
    .map_err(|e| errors::Error::from_sqlx(e, "Error pruning device tokens"))?;
  Ok(token)
}

/// Check whether a device is still paired
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***id*** - the ID of the device
pub async fn exists(db: &SqlitePool, id: i64) -> errors::Result<bool>
{
  let result = sqlx::query_scalar::<_, i64>(r#"SELECT COUNT(*) FROM device WHERE id = ?"#)
    .bind(id).fetch_one(db).await;
  match result {
    Ok(count) => Ok(count > 0),
    Err(e) => {
      let msg = format!("Error checking device with id '{id}'");
      log::error!("{msg}");
      Err(errors::Error::from_sqlx(e, &msg))
    }
  }
}

/// Get a device by ID from the database
///
/// - error on device not found
/// - error on other SQL errors
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***id*** - the ID of the device to fetch
pub async fn fetch_by_id(db: &SqlitePool, id: i64) -> errors::Result<model::Device>
{
  let result = sqlx::query_as::<_, model::Device>(
    AssertSqlSafe(format!(r#"SELECT {DEVICE_COLUMNS} FROM device WHERE id = ?"#)))
    .bind(id).fetch_one(db).await;
  match result {
    Ok(device) => Ok(device),
    Err(e) => {
      if errors::Error::is_sqlx_not_found(&e) {
        let msg = format!("Device with id '{id}' was not found");
        log::warn!("{msg}");
        return Err(errors::Error::from_sqlx(e, &msg));
      }
      let msg = format!("Error fetching device with id '{id}'");
      log::error!("{msg}");
      Err(errors::Error::from_sqlx(e, &msg))
    }
  }
}

/// Get all paired devices, oldest first
///
/// #### Parameters
/// - ***db*** - the database connection pool
pub async fn fetch_all(db: &SqlitePool) -> errors::Result<Vec<model::Device>>
{
  let result = sqlx::query_as::<_, model::Device>(
    AssertSqlSafe(format!(r#"SELECT {DEVICE_COLUMNS} FROM device ORDER BY created_at, id"#)))
    .fetch_all(db).await;
  match result {
    Ok(devices) => Ok(devices),
    Err(e) => {
      let msg = "Error fetching devices";
      log::error!("{msg}");
      Err(errors::Error::from_sqlx(e, msg))
    }
  }
}

/// Rename a device
///
/// - error on not found
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***id*** - the ID of the device
/// - ***name*** - the new name
pub async fn update_by_id(db: &SqlitePool, id: i64, name: &str) -> errors::Result<()>
{
  let name = validate_name(name)?;
  let device = fetch_by_id(db, id).await?;
  if device.name != name {
    let result = sqlx::query(r#"UPDATE device SET name = ? WHERE id = ?"#)
      .bind(&name).bind(id).execute(db).await;
    if let Err(e) = result {
      let msg = format!("Error updating device with id '{id}'");
      log::error!("{msg}");
      return Err(errors::Error::from_sqlx(e, &msg));
    }
  }
  Ok(())
}

/// Remove a device, revoking its token and any sessions opened on it
///
/// - error on not found
///
/// #### Parameters
/// - ***db*** - the database connection pool
/// - ***id*** - the ID of the device
pub async fn delete_by_id(db: &SqlitePool, id: i64) -> errors::Result<()>
{
  let device = fetch_by_id(db, id).await?;
  let result = sqlx::query(r#"DELETE FROM device WHERE id = ?"#).bind(id).execute(db).await;
  if let Err(e) = result {
    let msg = format!("Error deleting device with id '{id}'");
    log::error!("{msg}");
    return Err(errors::Error::from_sqlx(e, &msg));
  }
  log::info!("Device [{id}, {}] removed", device.name);
  Ok(())
}

// Check the device name is present and reasonably short, returning it trimmed
fn validate_name(name: &str) -> errors::Result<String>
{
  let name = name.trim();
  if name.is_empty() || name.chars().count() > 64 {
    let msg = "Device name must be between 1 and 64 characters";
    log::warn!("{msg}");
    return Err(errors::Error::http(StatusCode::UNPROCESSABLE_ENTITY, msg));
  }
  Ok(name.to_string())
}

#[cfg(test)]
mod tests
{
  use super::*;
  use crate::state;

  async fn paired(db: &SqlitePool, name: &str) -> (i64, String)
  {
    let code = create_pairing_code(db, name).await.unwrap();
    let paired = pair(db, &code.code).await.unwrap();
    (paired.device.id, paired.device_token.unwrap())
  }

  #[tokio::test]
  async fn test_pair_success()
  {
    let state = state::test().await;
    let code = create_pairing_code(state.db(), " Kitchen tablet ").await.unwrap();
    assert_eq!(code.name, "Kitchen tablet");
    assert_eq!(code.expires_in, PAIRING_CODE_TTL);

    // Codes are accepted in lower case without the dash
    let entered = code.code.replace('-', "").to_lowercase();
    let paired = pair(state.db(), &entered).await.unwrap();
    let token = paired.device_token.unwrap();
    assert_eq!(paired.device.name, "Kitchen tablet");
    assert!(token.starts_with("oneup_dev_"));

    // Only the hash of the token is stored
    let stored: String = sqlx::query_scalar("SELECT token_hash FROM device_token").fetch_one(state.db()).await.unwrap();
    assert_eq!(stored, auth::hash_secret(&token));

    let (device, _) = rotate(state.db(), &token).await.unwrap();
    assert_eq!(device.id, paired.device.id);
    assert!(device.last_seen_at.is_some());
  }

  #[tokio::test]
  async fn test_rotate_issues_new_token_each_time()
  {
    let state = state::test().await;
    let (id, a) = paired(state.db(), "Phone").await;
    let (_, b) = rotate(state.db(), &a).await.unwrap();
    let (_, c) = rotate(state.db(), &b).await.unwrap();
    assert_ne!(a, b);
    assert_ne!(b, c);
    let (device, _) = rotate(state.db(), &c).await.unwrap();
    assert_eq!(device.id, id);
  }

  #[tokio::test]
  async fn test_rotate_retry_after_lost_response()
  {
    let state = state::test().await;
    let (id, a) = paired(state.db(), "Phone").await;

    // The device never received B, so it tries A again, as often as it needs to
    let (_, _b) = rotate(state.db(), &a).await.unwrap();
    let (_, _b2) = rotate(state.db(), &a).await.unwrap();
    let (_, b3) = rotate(state.db(), &a).await.unwrap();

    // The replacement it finally got works, and the device is still paired
    let (_, c) = rotate(state.db(), &b3).await.unwrap();
    assert!(exists(state.db(), id).await.unwrap());

    // The lost replacements are gone without counting as reuse
    let err = rotate(state.db(), &_b).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNAUTHORIZED);
    assert!(exists(state.db(), id).await.unwrap());
    rotate(state.db(), &c).await.unwrap();
  }

  #[tokio::test]
  async fn test_rotate_reuse_removes_device()
  {
    let state = state::test().await;
    let (id, a) = paired(state.db(), "Phone").await;
    let (_, b) = rotate(state.db(), &a).await.unwrap();
    let (_, c) = rotate(state.db(), &b).await.unwrap();

    // A copy of A shows up after the device moved on
    let err = rotate(state.db(), &a).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNAUTHORIZED);
    assert!(!exists(state.db(), id).await.unwrap());

    // The current token died with the device
    assert!(rotate(state.db(), &c).await.is_err());
  }

  #[tokio::test]
  async fn test_rotate_thief_racing_ahead_removes_device()
  {
    let state = state::test().await;
    let (id, a) = paired(state.db(), "Phone").await;

    // A thief with a copy of A exchanges it twice before the device does
    let (_, t1) = rotate(state.db(), &a).await.unwrap();
    let (_, _t2) = rotate(state.db(), &t1).await.unwrap();

    // The device's A is now an old token, so the device is removed and the thief is out too
    assert!(rotate(state.db(), &a).await.is_err());
    assert!(!exists(state.db(), id).await.unwrap());
  }

  #[tokio::test]
  async fn test_rotate_thief_racing_once_is_displaced()
  {
    let state = state::test().await;
    let (id, a) = paired(state.db(), "Phone").await;

    // A thief exchanges A once; the device then uses A, which looks like a retry
    let (_, t1) = rotate(state.db(), &a).await.unwrap();
    let (_, b) = rotate(state.db(), &a).await.unwrap();

    // The thief's replacement was dropped; the device carries on
    assert!(rotate(state.db(), &t1).await.is_err());
    assert!(exists(state.db(), id).await.unwrap());
    rotate(state.db(), &b).await.unwrap();
  }

  #[tokio::test]
  async fn test_rotate_keeps_bounded_history()
  {
    let state = state::test().await;
    let (id, mut token) = paired(state.db(), "Phone").await;
    for _ in 0..(TOKEN_HISTORY + 5) {
      token = rotate(state.db(), &token).await.unwrap().1;
    }
    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM device_token WHERE device_id = ?")
      .bind(id).fetch_one(state.db()).await.unwrap();
    assert_eq!(count, TOKEN_HISTORY);
  }

  #[tokio::test]
  async fn test_pair_failure_code_used_twice()
  {
    let state = state::test().await;
    let code = create_pairing_code(state.db(), "Phone").await.unwrap();
    pair(state.db(), &code.code).await.unwrap();

    let err = pair(state.db(), &code.code).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNAUTHORIZED);
    assert_eq!(fetch_all(state.db()).await.unwrap().len(), 1);
  }

  #[tokio::test]
  async fn test_pair_failure_expired()
  {
    let state = state::test().await;
    let code = create_pairing_code(state.db(), "Phone").await.unwrap();
    sqlx::query("UPDATE pairing_code SET expires_at = datetime('subsec', '-1 seconds')")
      .execute(state.db()).await.unwrap();

    let err = pair(state.db(), &code.code).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNAUTHORIZED);
  }

  #[tokio::test]
  async fn test_pair_failure_locked_after_failed_attempts()
  {
    let state = state::test().await;
    let code = create_pairing_code(state.db(), "Phone").await.unwrap();
    for _ in 0..PAIRING_MAX_FAILED_ATTEMPTS {
      assert!(pair(state.db(), "0000-0000").await.is_err());
    }

    // The right code no longer works
    let err = pair(state.db(), &code.code).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNAUTHORIZED);
  }

  #[tokio::test]
  async fn test_create_pairing_code_failure_bad_name()
  {
    let state = state::test().await;
    let err = create_pairing_code(state.db(), "  ").await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNPROCESSABLE_ENTITY);
    let err = create_pairing_code(state.db(), &"x".repeat(65)).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNPROCESSABLE_ENTITY);
  }

  #[tokio::test]
  async fn test_update_and_delete()
  {
    let state = state::test().await;
    let (id, token) = paired(state.db(), "Phone").await;

    update_by_id(state.db(), id, "Kid's phone").await.unwrap();
    assert_eq!(fetch_by_id(state.db(), id).await.unwrap().name, "Kid's phone");

    delete_by_id(state.db(), id).await.unwrap();
    assert!(!exists(state.db(), id).await.unwrap());
    let err = rotate(state.db(), &token).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::UNAUTHORIZED);

    let err = delete_by_id(state.db(), id).await.unwrap_err().to_http();
    assert_eq!(err.status, StatusCode::NOT_FOUND);
  }
}
