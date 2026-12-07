use serde::{ Deserialize, Serialize};

/// Used during posts to create a pairing code for a new device
#[derive(Debug, Deserialize, Serialize)]
pub struct CreatePairingCode {
  pub name: String,
}

/// A newly created pairing code, only ever shown once
#[derive(Debug, Deserialize, Serialize)]
pub struct PairingCode {
  pub code: String,
  pub name: String,
  pub expires_in: i64,             // Seconds until the code expires
}

/// Used during posts to pair a device with a pairing code
#[derive(Debug, Deserialize, Serialize)]
pub struct PairDevice {
  pub code: String,

  /// Deliver the device token in an HttpOnly cookie instead of the body, for browsers
  #[serde(default)]
  pub cookie: bool,
}

/// Returned to a newly paired device; the token is never shown again, and is left out when it
/// went into a cookie
#[derive(Debug, Deserialize, Serialize)]
pub struct PairedDevice {
  #[serde(skip_serializing_if = "Option::is_none")]
  pub device_token: Option<String>,
  pub device: Device,
}

/// Returned from a device token exchange: a JWT and the device's next token, which is left out
/// when it went into a cookie
#[derive(Debug, Deserialize, Serialize)]
pub struct DeviceTokenResponse {
  pub access_token: String,
  pub token_type: String,
  #[serde(skip_serializing_if = "Option::is_none")]
  pub device_token: Option<String>,
}

/// Used during updates to rename a device
#[derive(Debug, Deserialize, Serialize)]
pub struct UpdateDevice {
  pub name: String,
}

/// Full device object from database, without the token hash
#[derive(Debug, Clone, Deserialize, Serialize, sqlx::FromRow)]
pub struct Device {
  pub id: i64,
  pub name: String,
  pub last_seen_at: Option<chrono::DateTime<chrono::Local>>,
  pub created_at: chrono::DateTime<chrono::Local>,
  pub updated_at: chrono::DateTime<chrono::Local>,
}
