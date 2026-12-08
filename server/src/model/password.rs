use serde::{ Deserialize, Serialize};

/// Used during posts to create a new password
#[derive(Debug, Deserialize, Serialize)]
pub struct CreatePassword {
  pub user_id: i64,
  pub password: String,
}

/// Passwords can be created and deleted but never updated

/// Full password object from database
/// - The salt and hash never leave the server: they're left out whenever it's serialized, e.g. in
///   API replies, so a leaked admin session or log can't be used to crack passwords offline
#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
pub struct Password {
  pub id: i64,
  #[serde(skip_serializing)]
  pub salt: String,
  #[serde(skip_serializing)]
  pub hash: String,
  pub user_id: i64,
  pub created_at: chrono::DateTime<chrono::Local>,
}