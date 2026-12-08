use std::sync::Arc;
use axum::{
  extract::{Request, State}, middleware::Next,
  http::{self, HeaderMap, StatusCode}, response::IntoResponse,
};

use crate::{db, state, model, errors::{Error, ErrorKind}, routes::Json, security::auth};

/// Login a user and generate a token to be used in subsequent requests
///
/// - With `AUTH_REQUIRED` on, the request must come from a paired device, i.e. carry its JWT
/// - A session opened on a device is tied to it and ends when the device is removed
/// - Passwords stored with an older algorithm are upgraded to Argon2id
pub async fn login(State(state): State<Arc<state::State>>, headers: HeaderMap,
  Json(dto): Json<model::LoginRequest>) -> Result<impl IntoResponse, Error>
{
  let unauthorized = || Error::http(StatusCode::UNAUTHORIZED, "Invalid handle or password");

  // Find the device the login comes from
  let device_id = match authenticate(&state, &headers).await {
    Ok(claims) if claims.kind == model::TokenKind::Device => Some(claims.sub),
    _ if state.config().auth_required => return Err(Error::http(StatusCode::UNAUTHORIZED,
      "Access denied: this device is not paired")),
    _ => None,
  };

  // Look up the user and their password. An unknown user, or one without a password, still costs
  // a full password hash, so neither the reply nor its timing tells which users exist.
  let account = match db::user::fetch_by_handle(state.db(), &dto.handle).await {
    Ok(user) => db::password::fetch_active(state.db(), user.id).await.ok().map(|password| (user, password)),
    Err(_) => None,
  };
  let credential = account.as_ref()
    .map(|(_, password)| model::Credential { salt: password.salt.clone(), hash: password.hash.clone() });
  let outdated = auth::verify_password(credential, &dto.password).await
    .map_err(|e| if e.kind == ErrorKind::Unauthorized { unauthorized() } else { e })?;
  let Some((user, password)) = account else { return Err(unauthorized()) };
  let roles = db::user::roles(state.db(), user.id).await.map_err(|_| unauthorized())?;

  // Upgrade passwords stored with an older algorithm or cost
  if outdated {
    let creds = auth::hash_password(&dto.password).await?;
    db::password::rehash(state.db(), password.id, &creds.salt, &creds.hash).await?;
    log::info!("Upgraded password hash for user [{}]", user.username);
  }

  // Generate JWT token
  let key = db::apikey::fetch_latest(state.db()).await?;
  let token = auth::encode_user_token(&key.value, &user, &roles, device_id)?;

  log::info!("User [{}, {}] logged in...", user.username, user.email);

  Ok((StatusCode::OK, Json(serde_json::json!(
    model::LoginResponse { access_token: token, token_type: "Bearer".to_string() }
  ))))
}

/// Middleware for routes any paired device may use
///
/// - With `AUTH_REQUIRED` off the routes stay open, as before devices existed
/// - Otherwise requires a valid JWT from a device that's still paired, or from a signed in user
///   whose device is still paired
pub async fn contributor(State(state): State<Arc<state::State>>,
  mut req: Request, next: Next) -> Result<impl IntoResponse, Error>
{
  if state.config().auth_required {
    let claims = authenticate(&state, req.headers()).await?;
    if claims.kind == model::TokenKind::User && claims.device_id.is_none() {
      return Err(Error::http(StatusCode::UNAUTHORIZED, "Access denied: this device is not paired"));
    }
    req.extensions_mut().insert(claims);
  }
  Ok(next.run(req).await)
}

/// Middleware for routes that need the admin password
///
/// - Requires a valid JWT from a password login by a user with the admin role
/// - With `AUTH_REQUIRED` on, that login must have been made on a device that's still paired
pub async fn admin(State(state): State<Arc<state::State>>,
  mut req: Request, next: Next) -> Result<impl IntoResponse, Error>
{
  let claims = authenticate(&state, req.headers()).await?;
  if !claims.is_admin() {
    return Err(Error::http(StatusCode::FORBIDDEN, "Access denied: admin password required"));
  }
  if state.config().auth_required && claims.device_id.is_none() {
    return Err(Error::http(StatusCode::UNAUTHORIZED, "Access denied: this device is not paired"));
  }
  req.extensions_mut().insert(claims);
  Ok(next.run(req).await)
}

/// Validate the request's Bearer JWT and return its claims
///
/// - Requires the authorization header "Authorization: Bearer <token>"
/// - Fails if the signature is invalid, the token expired, or the device it's tied to was removed
pub(crate) async fn authenticate(state: &state::State, headers: &HeaderMap) -> Result<model::JwtClaims, Error>
{
  let token = bearer_token(headers)?;

  // Decode the JWT token using the latest API key from the database
  let key = db::apikey::fetch_latest(state.db()).await?;
  let claims = auth::decode_jwt_token(&key.value, token)
    .map_err(|_| Error::http(StatusCode::UNAUTHORIZED, "Access denied: invalid or expired token"))?;

  // Removing a device ends its access right away rather than when its JWT expires
  if let Some(device_id) = claims.device_id {
    if !db::device::exists(state.db(), device_id).await? {
      return Err(Error::http(StatusCode::UNAUTHORIZED, "Access denied: this device was removed"));
    }
  }
  Ok(claims)
}

/// Extract the token from the "Authorization: Bearer <token>" header
pub(crate) fn bearer_token(headers: &HeaderMap) -> Result<&str, Error>
{
  let missing = || Error::http(StatusCode::UNAUTHORIZED, "Access denied: user not logged in");
  let header = headers.get(http::header::AUTHORIZATION).ok_or_else(missing)?
    .to_str().map_err(|_| missing())?;
  match header.split_once(' ') {
    Some((scheme, token)) if scheme.eq_ignore_ascii_case("bearer") && !token.trim().is_empty() => Ok(token.trim()),
    _ => Err(missing()),
  }
}

#[cfg(test)]
mod tests
{
  use super::{*, super::tests::login_as_admin};
  use axum::{
    body::Body,
    http::{header, Request, Method, StatusCode}
  };
  use tower::ServiceExt;
  use crate::{routes, state};

  #[tokio::test]
  async fn test_login_success()
  {
    let state = state::test().await;
    let (admin, access_token) = login_as_admin(state.clone()).await;
    
    // Verify roles are included in the response
    let key = db::apikey::fetch_latest(state.db()).await.unwrap();
    let decoded_token = auth::decode_jwt_token(&key.value, &access_token).unwrap();
    let roles = db::user::roles(state.db(), admin.id).await.unwrap();
    assert_eq!(decoded_token.roles, roles.iter().map(|r| r.name.clone()).collect::<Vec<_>>());
    assert!(decoded_token.is_admin());
    assert_eq!(decoded_token.device_id, None);
  }

  #[tokio::test]
  async fn test_login_invalid_password()
  {
    let state = state::test().await;
    let name = "user2";
    let email = "user2@foo.com";
    let password = "password123";
    let wrong_password = "wrongpassword";

    // Create user and insert password
    let user_id = db::user::insert(state.db(), &name, &email).await.unwrap();
    let creds = auth::hash_password(&password).await.unwrap();
    db::password::insert(state.db(), user_id, &creds.salt, &creds.hash).await.unwrap();

    // Attempt to login with incorrect password
    let req = Request::builder().method(Method::POST)
      .uri("/api/login")
      .header(header::CONTENT_TYPE, "application/json")
      .body(Body::from(serde_json::to_vec(&serde_json::json!(
        model::LoginRequest { handle: email.to_string(), password: wrong_password.to_string() }))
      .unwrap())).unwrap();
    let res = routes::init(state.clone()).oneshot(req).await.unwrap();
    assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
  }

  #[tokio::test]
  async fn test_login_no_password_set()
  {
    let state = state::test().await;
    let name = "user3";
    let email = "user3@foo.com";

    // Create user without setting a password
    db::user::insert(state.db(), &name, &email).await.unwrap();

    // Attempt to login without a password set
    let req = Request::builder().method(Method::POST)
      .uri("/api/login")
      .header(header::CONTENT_TYPE, "application/json")
      .body(Body::from(serde_json::to_vec(&serde_json::json!(
        model::LoginRequest { handle: email.to_string(), password: "somepassword".to_string() }))
      .unwrap())).unwrap();
    let res = routes::init(state.clone()).oneshot(req).await.unwrap();
    assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
  }
}