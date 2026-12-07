use serde::{ Deserialize, Serialize};

/// Expected request body for login
#[derive(Debug, Deserialize, Serialize)]
pub struct LoginRequest {
  pub handle: String,
  pub password: String,
}

/// Login response going back to the caller
#[derive(Debug, Deserialize, Serialize)]
pub struct LoginResponse {
  pub access_token: String,
  pub token_type: String,
}

// Credential structure used to keep the salt and hash together
#[derive(Debug, Clone)]
pub struct Credential {
  pub salt: String,
  pub hash: String,
}

/// Who a JWT was issued to
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum TokenKind {
  User,                            // Signed in with a password
  Device,                          // A paired device exchanging its device token
}

/// JWT claims structure used during token generation and validation
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct JwtClaims {
  pub sub: i64,                    // User or device ID, depending on kind
  pub kind: TokenKind,             // Who the token was issued to
  pub name: String,                // Username or device name
  pub roles: Vec<String>,          // Role names; devices are always contributors
  pub device_id: Option<i64>,      // Paired device the token is tied to, if any
  pub exp: usize,                  // Expiration time in seconds
}

impl JwtClaims {
  /// Whether these claims grant admin access: a user who signed in with a password and has the
  /// admin role. Devices are never admins.
  pub fn is_admin(&self) -> bool {
    self.kind == TokenKind::User && self.roles.iter().any(|r| r == crate::security::auth::ADMIN_ROLE)
  }
}

/// Used during posts to login a user
#[derive(Debug, Deserialize, Serialize, sqlx::FromRow)]
pub struct ApiKey {
  pub id: i64,
  pub value: String,
  pub revoked: bool,
  pub created_at: chrono::DateTime<chrono::Local>,
  pub updated_at: chrono::DateTime<chrono::Local>,
}
