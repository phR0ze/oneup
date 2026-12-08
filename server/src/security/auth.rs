use ring::rand::SecureRandom;
use ring::{digest, pbkdf2, rand};
use std::num::NonZeroU32;
use argon2::password_hash::{PasswordHash, PasswordHasher, PasswordVerifier, SaltString};
use axum::http::StatusCode;

use crate::{errors, model};

// -------------------------------------------------------------------------------------------------
// Algorithm choices, kept together so they can be reviewed and changed in one place
// -------------------------------------------------------------------------------------------------

// JWTs are signed with HMAC-SHA512 using the server's random 768-bit signing key
const JWT_ALG: jsonwebtoken::Algorithm = jsonwebtoken::Algorithm::HS512;

// Lifetime of every JWT in seconds; clients renew them with their device token or the password
pub const JWT_EXP: usize = 15 * 60;

// Argon2id cost: 64 MiB, 3 passes, 4 lanes (RFC 9106's second recommended option)
#[cfg(not(test))]
const ARGON2_PARAMS: (u32, u32, u32) = (64 * 1024, 3, 4);
#[cfg(test)]
const ARGON2_PARAMS: (u32, u32, u32) = (256, 1, 1); // Keep the test suite fast

// Most Argon2id hashes computed at once. Each holds its full memory cost (64 MiB) while it runs,
// so this caps password hashing at 128 MiB however many logins arrive; the rest wait their turn.
const MAX_CONCURRENT_HASHES: usize = 2;
static HASH_PERMITS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(MAX_CONCURRENT_HASHES);

// Legacy PBKDF2 settings, only used to verify passwords stored before Argon2id; a successful login
// replaces them with an Argon2id hash
static PBKDF2_ALG: pbkdf2::Algorithm = pbkdf2::PBKDF2_HMAC_SHA256;
const PBKDF2_ITERS: NonZeroU32 = NonZeroU32::new(100_000).unwrap();

// Device and pairing code secrets are stored as SHA-384 hashes
static SECRET_HASH_ALG: &digest::Algorithm = &digest::SHA384;

// Device tokens carry 256 random bits and a prefix that makes them recognizable if leaked
const DEVICE_TOKEN_PREFIX: &str = "oneup_dev_";
const DEVICE_TOKEN_BYTES: usize = 32;

// Pairing codes are 8 Crockford base32 characters (40 bits), shown as XXXX-XXXX
const PAIRING_CODE_ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const PAIRING_CODE_LEN: usize = 8;

// Setup keys are 24 Crockford base32 characters (120 bits), shown as XXXX-XXXX-...
const SETUP_KEY_LEN: usize = 24;

// Role names
pub const ADMIN_ROLE: &str = "admin";
pub const CONTRIBUTOR_ROLE: &str = "contributor";

// -------------------------------------------------------------------------------------------------
// Passwords
// -------------------------------------------------------------------------------------------------

/// Check the given password against the password policy
/// - ***password*** the password to check
pub fn check_password_policy(password: &str) -> errors::Result<()>
{
  // Password must be at least 8 characters
  if password.len() < 8 {
    return Err(errors::Error::http(
      StatusCode::UNPROCESSABLE_ENTITY,
      "Password does not meet password policy requirements"));
  }

  Ok(())
}

// Argon2id hasher with the configured cost
fn argon2() -> errors::Result<argon2::Argon2<'static>>
{
  let (m_cost, t_cost, p_cost) = ARGON2_PARAMS;
  let params = argon2::Params::new(m_cost, t_cost, p_cost, None).map_err(|_| internal("Invalid Argon2 parameters"))?;
  Ok(argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params))
}

/// Hash the password with Argon2id and a random 16-byte salt
/// - The hash is a PHC string (`$argon2id$v=19$m=...,t=...,p=...$salt$hash`) that records the
///   parameters, so they can be raised later without breaking existing passwords
/// - The salt is returned separately as well since the password table stores it in its own column
/// - Runs on the blocking thread pool, at most `MAX_CONCURRENT_HASHES` at a time
pub async fn hash_password(password: &str) -> errors::Result<model::Credential>
{
  let password = password.to_string();
  run_hash(move || hash_password_now(&password)).await
}

/// Verify the password against the stored credential
/// - Argon2id PHC hashes are verified with the parameters they record
/// - Anything else is a legacy PBKDF2-HMAC-SHA256 hash with a separate base64 salt
/// - Without a credential (unknown user, or no password set) the password is hashed anyway and
///   then rejected, so the reply takes as long as for a wrong password and doesn't reveal which
///   users exist
/// - Returns whether the credential should be replaced with a fresh Argon2id hash
/// - Runs on the blocking thread pool, at most `MAX_CONCURRENT_HASHES` at a time
pub async fn verify_password(credential: Option<model::Credential>, password: &str) -> errors::Result<bool>
{
  let password = password.to_string();
  run_hash(move || match credential {
    Some(credential) => verify_password_now(&credential, &password),
    None => {
      hash_password_now(&password)?;
      Err(verification_failed())
    }
  }).await
}

// Run a password hash on the blocking thread pool once a permit is free. The permit moves into
// the task, so a client that hangs up mid-hash can't start another one before this one finishes.
async fn run_hash<T: Send + 'static>(f: impl FnOnce() -> errors::Result<T> + Send + 'static)
  -> errors::Result<T>
{
  let permit = HASH_PERMITS.acquire().await.map_err(|_| internal("Password hashing is unavailable"))?;
  tokio::task::spawn_blocking(move || {
    let _permit = permit;
    f()
  }).await.map_err(|_| internal("Password hashing failed"))?
}

fn hash_password_now(password: &str) -> errors::Result<model::Credential>
{
  let salt = SaltString::encode_b64(&random_bytes::<16>()?)
    .map_err(|_| internal("Failed to encode password salt"))?;
  let hash = argon2()?.hash_password(password.as_bytes(), &salt)
    .map_err(|_| internal("Failed to hash password"))?;

  Ok(model::Credential {
    salt: salt.as_str().to_string(),
    hash: hash.to_string(),
  })
}

fn verify_password_now(credential: &model::Credential, password: &str) -> errors::Result<bool>
{
  if credential.hash.starts_with("$argon2") {
    let parsed = PasswordHash::new(&credential.hash).map_err(|_| verification_failed())?;
    argon2()?.verify_password(password.as_bytes(), &parsed).map_err(|_| verification_failed())?;

    // Rehash when the stored hash was made with different settings than the current ones
    let current = argon2::Params::try_from(&parsed).ok();
    let (m_cost, t_cost, p_cost) = ARGON2_PARAMS;
    let outdated = parsed.algorithm != argon2::Algorithm::Argon2id.ident()
      || current.map_or(true, |p| (p.m_cost(), p.t_cost(), p.p_cost()) != (m_cost, t_cost, p_cost));
    return Ok(outdated);
  }

  pbkdf2::verify(
    PBKDF2_ALG, PBKDF2_ITERS,
    &base64::decode(&credential.salt)?,
    password.as_bytes(),
    &base64::decode(&credential.hash)?).map_err(|_| verification_failed())?;
  Ok(true)
}

fn verification_failed() -> errors::Error
{
  errors::Error::http(StatusCode::UNAUTHORIZED, "Password verification failed")
}

// -------------------------------------------------------------------------------------------------
// JWTs
// -------------------------------------------------------------------------------------------------

/// Generate a JWT for a user who signed in with their password
///
/// - ***secret*** is the JWT signing key
/// - ***user*** is the signed in user
/// - ***roles*** are the user's roles, included by name
/// - ***device_id*** is the paired device the user signed in on, if any; the session ends when
///   that device is removed
pub fn encode_user_token(secret: &str, user: &model::User, roles: &[model::Role],
  device_id: Option<i64>) -> errors::Result<String>
{
  encode_jwt_token(secret, &model::JwtClaims {
    sub: user.id,
    kind: model::TokenKind::User,
    name: user.username.clone(),
    roles: roles.iter().map(|r| r.name.clone()).collect(),
    device_id,
    exp: expiry(),
  })
}

/// Generate a JWT for a paired device, which always has the contributor role
///
/// - ***secret*** is the JWT signing key
/// - ***device*** is the paired device
pub fn encode_device_token(secret: &str, device: &model::Device) -> errors::Result<String>
{
  encode_jwt_token(secret, &model::JwtClaims {
    sub: device.id,
    kind: model::TokenKind::Device,
    name: device.name.clone(),
    roles: vec![CONTRIBUTOR_ROLE.to_string()],
    device_id: Some(device.id),
    exp: expiry(),
  })
}

/// Sign the given claims
pub fn encode_jwt_token(secret: &str, claims: &model::JwtClaims) -> errors::Result<String>
{
  let header = jsonwebtoken::Header::new(JWT_ALG);
  let encoding_key = jsonwebtoken::EncodingKey::from_secret(secret.as_bytes());

  jsonwebtoken::encode(&header, claims, &encoding_key)
    .map_err(|_| internal("Failed to generate JWT token"))
}

/// Decode a JWT token and return the claims
///
/// - Fails if the token is expired
/// - Fails if the token is not signed correctly or with another algorithm
/// - ***secret*** is the JWT signing key
/// - ***token*** is the JWT token to decode
pub fn decode_jwt_token(secret: &str, token: &str) -> errors::Result<model::JwtClaims>
{
  let decoding_key = jsonwebtoken::DecodingKey::from_secret(secret.as_bytes());
  let validation = jsonwebtoken::Validation::new(JWT_ALG);

  // Decode the token and validate the signature
  let token_data = jsonwebtoken::decode::<model::JwtClaims>(token, &decoding_key, &validation).map_err(|_| {
    errors::Error::http(StatusCode::UNAUTHORIZED, "Invalid JWT token")
  })?;

  // Check if the token has expired
  if token_data.claims.exp < chrono::Utc::now().timestamp() as usize {
    return Err(errors::Error::http(StatusCode::UNAUTHORIZED, "JWT token has expired"));
  }

  Ok(token_data.claims)
}

// Expiration timestamp for a new JWT
fn expiry() -> usize
{
  (chrono::Utc::now() + chrono::Duration::seconds(JWT_EXP as i64)).timestamp() as usize
}

// -------------------------------------------------------------------------------------------------
// Devices and pairing codes
// -------------------------------------------------------------------------------------------------

/// Generate a new random device token
pub fn generate_device_token() -> errors::Result<String>
{
  let bytes = random_bytes::<DEVICE_TOKEN_BYTES>()?;
  // URL-safe base64 without padding
  let encoded: String = base64::encode(bytes).chars().filter(|c| *c != '=')
    .map(|c| match c { '+' => '-', '/' => '_', c => c }).collect();
  Ok(format!("{DEVICE_TOKEN_PREFIX}{encoded}"))
}

/// Generate a new random pairing code formatted as XXXX-XXXX
pub fn generate_pairing_code() -> errors::Result<String>
{
  random_code::<PAIRING_CODE_LEN>()
}

/// Generate a random one-time key for setting up a new server, formatted as XXXX-XXXX-XXXX-...
pub fn generate_setup_key() -> errors::Result<String>
{
  random_code::<SETUP_KEY_LEN>()
}

/// Normalize a user-entered pairing code or setup key the Crockford way: ignore case, spaces and dashes, and
/// read the look-alikes O as 0 and I or L as 1
pub fn normalize_code(code: &str) -> String
{
  code.chars()
    .filter(|c| !c.is_whitespace() && *c != '-')
    .map(|c| match c.to_ascii_uppercase() {
      'O' => '0',
      'I' | 'L' => '1',
      c => c,
    })
    .collect()
}

/// Hash a device token or pairing code for storage and lookup
pub fn hash_secret(secret: &str) -> String
{
  digest::digest(SECRET_HASH_ALG, secret.as_bytes()).as_ref().iter()
    .map(|b| format!("{b:02x}")).collect()
}

// -------------------------------------------------------------------------------------------------
// Helpers
// -------------------------------------------------------------------------------------------------

// Random Crockford base32 code of N characters, dash-separated in groups of 4
fn random_code<const N: usize>() -> errors::Result<String>
{
  // 256 is a multiple of the 32 letter alphabet, so masking each byte keeps the choice uniform
  let bytes = random_bytes::<N>()?;
  let chars: Vec<char> = bytes.iter().map(|b| PAIRING_CODE_ALPHABET[(b & 31) as usize] as char).collect();
  Ok(chars.chunks(4).map(|group| group.iter().collect::<String>()).collect::<Vec<_>>().join("-"))
}

// Fill an array from the system's secure random number generator
fn random_bytes<const N: usize>() -> errors::Result<[u8; N]>
{
  let mut bytes = [0u8; N];
  rand::SystemRandom::new().fill(&mut bytes).map_err(|_| internal("Failed to generate random bytes"))?;
  Ok(bytes)
}

fn internal(msg: &str) -> errors::Error
{
  errors::Error::http(StatusCode::INTERNAL_SERVER_ERROR, msg)
}

#[cfg(test)]
mod tests
{
  use super::*;

  fn user() -> model::User
  {
    model::User {
      id: 1,
      username: "user1".to_string(),
      email: "user1@foo.com".to_string(),
      created_at: chrono::Utc::now().with_timezone(&chrono::Local),
      updated_at: chrono::Utc::now().with_timezone(&chrono::Local),
    }
  }

  fn roles() -> Vec<model::Role>
  {
    vec![
      model::Role { id: 1, name: "admin".to_string(), builtin: true, created_at: chrono::Utc::now().with_timezone(&chrono::Local), updated_at: chrono::Utc::now().with_timezone(&chrono::Local) },
      model::Role { id: 2, name: "user".to_string(), builtin: false, created_at: chrono::Utc::now().with_timezone(&chrono::Local), updated_at: chrono::Utc::now().with_timezone(&chrono::Local) },
    ]
  }

  #[test]
  fn test_encode_and_decode_user_token_success()
  {
    let jwt = encode_user_token("secret", &user(), &roles(), Some(7)).unwrap();
    let claims = decode_jwt_token("secret", &jwt).unwrap();

    assert_eq!(claims.sub, 1);
    assert_eq!(claims.kind, model::TokenKind::User);
    assert_eq!(claims.name, "user1");
    assert_eq!(claims.roles, vec!["admin".to_string(), "user".to_string()]);
    assert_eq!(claims.device_id, Some(7));
    assert!(claims.is_admin());
    assert!(claims.exp > 0);
  }

  #[test]
  fn test_encode_and_decode_device_token_success()
  {
    let device = model::Device {
      id: 3,
      name: "Tablet".to_string(),
      last_seen_at: None,
      created_at: chrono::Utc::now().with_timezone(&chrono::Local),
      updated_at: chrono::Utc::now().with_timezone(&chrono::Local),
    };
    let jwt = encode_device_token("secret", &device).unwrap();
    let claims = decode_jwt_token("secret", &jwt).unwrap();

    assert_eq!(claims.sub, 3);
    assert_eq!(claims.kind, model::TokenKind::Device);
    assert_eq!(claims.roles, vec![CONTRIBUTOR_ROLE.to_string()]);
    assert_eq!(claims.device_id, Some(3));
    assert!(!claims.is_admin());
  }

  #[test]
  fn test_decode_jwt_token_uses_hs512()
  {
    let jwt = encode_user_token("secret", &user(), &roles(), None).unwrap();
    let header = jsonwebtoken::decode_header(&jwt).unwrap();
    assert_eq!(header.alg, jsonwebtoken::Algorithm::HS512);
  }

  #[test]
  fn test_decode_jwt_token_failure_other_algorithm()
  {
    let claims = model::JwtClaims {
      sub: 1, kind: model::TokenKind::User, name: "user1".to_string(),
      roles: vec!["admin".to_string()], device_id: None, exp: expiry(),
    };
    let jwt = jsonwebtoken::encode(&jsonwebtoken::Header::default(), &claims,
      &jsonwebtoken::EncodingKey::from_secret(b"secret")).unwrap();

    let err = decode_jwt_token("secret", &jwt).unwrap_err();
    assert_eq!(err.kind, errors::ErrorKind::Unauthorized);
    assert_eq!(err.msg, "Invalid JWT token");
  }

  #[test]
  fn test_decode_jwt_token_failure_wrong_private_key()
  {
    let jwt = encode_user_token("secret", &user(), &roles(), None).unwrap();

    let err = decode_jwt_token("bad key", &jwt).unwrap_err();
    assert_eq!(err.kind, errors::ErrorKind::Unauthorized);
    assert_eq!(err.msg, "Invalid JWT token");
  }

  #[test]
  fn test_decode_jwt_token_failure_expired()
  {
    // Create a token with an expiration well past the default leeway
    let claims = model::JwtClaims {
      sub: 1, kind: model::TokenKind::User, name: "user1".to_string(),
      roles: vec!["admin".to_string()], device_id: None,
      exp: (chrono::Utc::now() - chrono::Duration::seconds(120)).timestamp() as usize,
    };
    let jwt = encode_jwt_token("secret", &claims).unwrap();

    let err = decode_jwt_token("secret", &jwt).unwrap_err();
    assert_eq!(err.kind, errors::ErrorKind::Unauthorized);
  }

  #[tokio::test]
  async fn test_hash_and_verify_password()
  {
    let password  = "test123";
    let credential = hash_password(&password).await.unwrap();
    assert!(credential.hash.starts_with("$argon2id$"));
    assert_eq!(verify_password(Some(credential.clone()), &password).await.unwrap(), false);

    let err = verify_password(Some(credential), "foobar").await.unwrap_err();
    assert_eq!(err.kind, errors::ErrorKind::Unauthorized);
    assert_eq!(err.msg, "Password verification failed");
  }

  #[tokio::test]
  async fn test_verify_password_without_credential_fails_like_a_wrong_password()
  {
    let err = verify_password(None, "test123").await.unwrap_err();
    assert_eq!(err.kind, errors::ErrorKind::Unauthorized);
    assert_eq!(err.msg, "Password verification failed");
  }

  #[tokio::test]
  async fn test_concurrent_hashes_all_complete()
  {
    let tasks: Vec<_> = (0..4 * MAX_CONCURRENT_HASHES)
      .map(|i| tokio::spawn(async move { hash_password(&format!("password{i}")).await }))
      .collect();
    for task in tasks {
      assert!(task.await.unwrap().is_ok());
    }
  }

  #[tokio::test]
  async fn test_verify_legacy_pbkdf2_password_needs_rehash()
  {
    let password = "test123";
    let salt = [7u8; 16];
    let mut hash = [0u8; digest::SHA256_OUTPUT_LEN];
    pbkdf2::derive(PBKDF2_ALG, PBKDF2_ITERS, &salt, password.as_bytes(), &mut hash);
    let credential = model::Credential { salt: base64::encode(&salt), hash: base64::encode(&hash) };

    assert_eq!(verify_password(Some(credential.clone()), password).await.unwrap(), true);
    assert!(verify_password(Some(credential), "foobar").await.is_err());
  }

  #[test]
  fn test_generate_device_token()
  {
    let token = generate_device_token().unwrap();
    assert!(token.starts_with(DEVICE_TOKEN_PREFIX));
    assert_eq!(token.len(), DEVICE_TOKEN_PREFIX.len() + 43);
    assert_ne!(token, generate_device_token().unwrap());
  }

  #[test]
  fn test_generate_and_normalize_code()
  {
    let code = generate_pairing_code().unwrap();
    assert_eq!(code.len(), 9);
    assert_eq!(&code[4..5], "-");
    assert!(normalize_code(&code).bytes().all(|b| PAIRING_CODE_ALPHABET.contains(&b)));
    assert_eq!(normalize_code(" k7qx-m2pd "), "K7QXM2PD");
    assert_eq!(normalize_code("oil0"), "0110");
  }

  #[test]
  fn test_generate_setup_key()
  {
    let key = generate_setup_key().unwrap();
    assert_eq!(key.len(), 29);
    assert!(key.split('-').all(|group| group.len() == 4
      && group.bytes().all(|b| PAIRING_CODE_ALPHABET.contains(&b))));
    assert_ne!(key, generate_setup_key().unwrap());
  }

  #[test]
  fn test_hash_secret()
  {
    assert_eq!(hash_secret("abc").len(), 96);
    assert_eq!(hash_secret("abc"), hash_secret("abc"));
    assert_ne!(hash_secret("abc"), hash_secret("abd"));
  }
}
