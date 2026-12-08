use std::sync::Arc;
use axum::{
  http::{header, HeaderMap, HeaderValue, StatusCode}, extract::{Path, State},
  response::{IntoResponse, Response},
};
use crate::{db, state, model, routes::{auth::bearer_token, Json}, errors::Error, security::auth};

// Browsers keep their device token in this HttpOnly cookie, sent only to the token exchange
const DEVICE_COOKIE: &str = "oneup_device";
const DEVICE_COOKIE_PATH: &str = "/api/devices/token";
const DEVICE_COOKIE_MAX_AGE: i64 = 400 * 24 * 60 * 60; // The most browsers allow; renewed on use

/// Create a one-time pairing code for a new device
///
/// - POST handler for `/devices/pairing-codes`, admin only
pub async fn create_pairing_code(State(state): State<Arc<state::State>>,
  Json(dto): Json<model::CreatePairingCode>) -> Result<impl IntoResponse, Error>
{
  let code = db::device::create_pairing_code(state.db(), &dto.name).await?;
  Ok((StatusCode::CREATED, Json(serde_json::json!(code))))
}

/// Pair a device with a pairing code, returning its first device token
///
/// - POST handler for `/devices/pair`, open to anyone with a valid code
/// - With `cookie` set (browsers) the token goes into an HttpOnly cookie instead of the body
pub async fn pair(State(state): State<Arc<state::State>>,
  Json(dto): Json<model::PairDevice>) -> Result<Response, Error>
{
  let mut paired = db::device::pair(state.db(), &dto.code).await?;
  if dto.cookie {
    let token = paired.device_token.take().unwrap_or_default();
    return Ok(with_cookie((StatusCode::CREATED, Json(serde_json::json!(paired))).into_response(), &token));
  }
  Ok((StatusCode::CREATED, Json(serde_json::json!(paired))).into_response())
}

/// Exchange a device token for a short-lived JWT and the device's next token
///
/// - POST handler for `/devices/token` with "Authorization: Bearer <device token>", or from a
///   browser with the device cookie
/// - Every token works once (refresh token rotation); the reply carries its replacement in the
///   body, or in the cookie when the token came from one
pub async fn token(State(state): State<Arc<state::State>>, headers: HeaderMap) -> Result<Response, Error>
{
  let from_cookie = headers.get(header::AUTHORIZATION).is_none();
  let presented = match from_cookie {
    true => device_cookie(&headers)
      .ok_or_else(|| Error::http(StatusCode::UNAUTHORIZED, "Device is not paired"))?,
    false => bearer_token(&headers)?.to_string(),
  };

  let (device, next) = match db::device::rotate(state.db(), &presented).await {
    Ok(rotated) => rotated,
    Err(e) if from_cookie => return Ok(clear_cookie(e.into_response())),
    Err(e) => return Err(e),
  };
  let key = db::apikey::fetch_latest(state.db()).await?;
  let access_token = auth::encode_device_token(&key.value, &device)?;

  let body = |device_token| Json(serde_json::json!(model::DeviceTokenResponse {
    access_token: access_token.clone(), token_type: "Bearer".to_string(), device_token,
  }));
  Ok(match from_cookie {
    true => with_cookie(body(None).into_response(), &next),
    false => body(Some(next)).into_response(),
  })
}

// Read the device token from the request's cookies
fn device_cookie(headers: &HeaderMap) -> Option<String>
{
  headers.get_all(header::COOKIE).iter()
    .filter_map(|v| v.to_str().ok())
    .flat_map(|v| v.split(';'))
    .filter_map(|pair| pair.trim().split_once('='))
    .find(|(name, _)| *name == DEVICE_COOKIE)
    .map(|(_, value)| value.to_string())
    .filter(|value| !value.is_empty())
}

// Attach the device token as an HttpOnly cookie that scripts can't read
pub(crate) fn with_cookie(mut response: Response, token: &str) -> Response
{
  set_cookie(&mut response, token, DEVICE_COOKIE_MAX_AGE);
  response
}

// Tell the browser to drop the device cookie
fn clear_cookie(mut response: Response) -> Response
{
  set_cookie(&mut response, "", 0);
  response
}

fn set_cookie(response: &mut Response, token: &str, max_age: i64)
{
  let cookie = format!("{DEVICE_COOKIE}={token}; Path={DEVICE_COOKIE_PATH}; Max-Age={max_age}; HttpOnly; Secure; SameSite=Strict");
  if let Ok(value) = HeaderValue::from_str(&cookie) {
    response.headers_mut().append(header::SET_COOKIE, value);
  }
}

/// Get all paired devices
///
/// - GET handler for `/devices`, admin only
pub async fn get(State(state): State<Arc<state::State>>) -> Result<impl IntoResponse, Error>
{
  Ok(Json(db::device::fetch_all(state.db()).await?))
}

/// Rename a device
///
/// - PUT handler for `/devices/{id}`, admin only
pub async fn update_by_id(State(state): State<Arc<state::State>>,
  Path(id): Path<i64>, Json(dto): Json<model::UpdateDevice>) -> Result<impl IntoResponse, Error>
{
  Ok(Json(db::device::update_by_id(state.db(), id, &dto.name).await?))
}

/// Remove a device, revoking its access immediately
///
/// - DELETE handler for `/devices/{id}`, admin only
pub async fn delete_by_id(State(state): State<Arc<state::State>>,
  Path(id): Path<i64>) -> Result<impl IntoResponse, Error>
{
  Ok(Json(db::device::delete_by_id(state.db(), id).await?))
}

#[cfg(test)]
mod tests
{
  use super::*;
  use axum::{body::Body, http::{header, Method, Request}, Router};
  use http_body_util::BodyExt;
  use tower::ServiceExt;
  use crate::routes;

  // Send a request with an optional bearer token and JSON body, returning the status and body
  async fn send(app: &Router, method: Method, uri: &str, token: Option<&str>,
    body: Option<serde_json::Value>) -> (StatusCode, serde_json::Value)
  {
    let mut req = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
      req = req.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let req = match body {
      Some(body) => req.header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(serde_json::to_vec(&body).unwrap())).unwrap(),
      None => req.body(Body::empty()).unwrap(),
    };
    let res = app.clone().oneshot(req).await.unwrap();
    let status = res.status();
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null))
  }

  // Log in as admin, sending the device JWT if given
  async fn admin_token(app: &Router, device_jwt: Option<&str>) -> (StatusCode, String)
  {
    let (status, body) = send(app, Method::POST, "/api/login", device_jwt,
      Some(serde_json::json!({"handle": crate::state::TEST_ADMIN_USERNAME, "password": crate::state::TEST_ADMIN_PASSWORD}))).await;
    (status, body["access_token"].as_str().unwrap_or_default().to_string())
  }

  // Create a pairing code as admin, pair with it, then exchange the device token for a JWT
  async fn pair_device(app: &Router, admin_jwt: &str, name: &str) -> (i64, String, String)
  {
    let (status, code) = send(app, Method::POST, "/api/devices/pairing-codes", Some(admin_jwt),
      Some(serde_json::json!({"name": name}))).await;
    assert_eq!(status, StatusCode::CREATED);
    let (status, paired) = send(app, Method::POST, "/api/devices/pair", None,
      Some(serde_json::json!({"code": code["code"]}))).await;
    assert_eq!(status, StatusCode::CREATED);
    let device_token = paired["device_token"].as_str().unwrap().to_string();
    let (status, jwt) = send(app, Method::POST, "/api/devices/token", Some(&device_token), None).await;
    assert_eq!(status, StatusCode::OK);

    // The exchange rotated the device token
    let next = jwt["device_token"].as_str().unwrap().to_string();
    assert_ne!(next, device_token);
    (paired["device"]["id"].as_i64().unwrap(), next, jwt["access_token"].as_str().unwrap().to_string())
  }

  #[tokio::test]
  async fn test_open_mode_keeps_contributor_routes_open()
  {
    let app = routes::init(crate::state::test().await);

    let (status, _) = send(&app, Method::GET, "/api/points", None, None).await;
    assert_eq!(status, StatusCode::OK);

    // Admin routes still need the password
    let (status, _) = send(&app, Method::GET, "/api/devices", None, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (status, _) = send(&app, Method::GET, "/api/passwords?user_id=1", None, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
  }

  #[tokio::test]
  async fn test_pairing_flow_and_contributor_access()
  {
    let state = crate::state::test().await;
    let app = routes::init(state.clone());
    let (_, admin_jwt) = admin_token(&app, None).await;
    let (device_id, _, device_jwt) = pair_device(&app, &admin_jwt, "Kitchen tablet").await;

    // Turn on AUTH_REQUIRED with the same database
    let config = model::Config { auth_required: true, ..state.config().clone() };
    let app = routes::init(Arc::new(state::State::new(config, state.db().clone())));

    // No credential: nothing but health, login and pairing
    let (status, _) = send(&app, Method::GET, "/api/health", None, None).await;
    assert_eq!(status, StatusCode::OK);
    let (status, _) = send(&app, Method::GET, "/api/points", None, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    // A paired device can read and add points
    let (status, _) = send(&app, Method::GET, "/api/points", Some(&device_jwt), None).await;
    assert_eq!(status, StatusCode::OK);
    let (status, _) = send(&app, Method::POST, "/api/points", Some(&device_jwt),
      Some(serde_json::json!({"value": 1, "user_id": 1, "action_id": 1}))).await;
    assert_eq!(status, StatusCode::CREATED);

    // ...but not admin routes
    for (method, uri) in [(Method::GET, "/api/devices"), (Method::DELETE, "/api/users/1"),
      (Method::GET, "/api/passwords?user_id=1")]
    {
      let (status, _) = send(&app, method, uri, Some(&device_jwt), None).await;
      assert_eq!(status, StatusCode::FORBIDDEN, "{uri}");
    }

    // The admin password on the paired device unlocks admin routes
    let (status, admin_jwt) = admin_token(&app, Some(&device_jwt)).await;
    assert_eq!(status, StatusCode::OK);
    let (status, devices) = send(&app, Method::GET, "/api/devices", Some(&admin_jwt), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(devices[0]["id"].as_i64(), Some(device_id));
    assert!(devices[0].get("token_hash").is_none());
  }

  #[tokio::test]
  async fn test_login_requires_paired_device()
  {
    let app = routes::init(crate::state::test_auth_required().await);
    let (status, _) = admin_token(&app, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    let (status, _) = admin_token(&app, Some("not-a-jwt")).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
  }

  #[tokio::test]
  async fn test_admin_session_without_device_rejected_when_auth_required()
  {
    let state = crate::state::test().await;
    let (_, admin_jwt) = admin_token(&routes::init(state.clone()), None).await;

    let config = model::Config { auth_required: true, ..state.config().clone() };
    let app = routes::init(Arc::new(state::State::new(config, state.db().clone())));
    let (status, _) = send(&app, Method::GET, "/api/devices", Some(&admin_jwt), None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
  }

  #[tokio::test]
  async fn test_removing_device_revokes_it_immediately()
  {
    let state = crate::state::test().await;
    let app = routes::init(state.clone());
    let (_, admin_jwt) = admin_token(&app, None).await;
    let (device_id, device_token, device_jwt) = pair_device(&app, &admin_jwt, "Phone").await;

    let config = model::Config { auth_required: true, ..state.config().clone() };
    let app = routes::init(Arc::new(state::State::new(config, state.db().clone())));
    let (_, device_admin_jwt) = admin_token(&app, Some(&device_jwt)).await;

    // Remove it with an admin session from a second device
    let (_, _, other_jwt) = pair_device(&app, &device_admin_jwt, "Laptop").await;
    let (_, other_admin_jwt) = admin_token(&app, Some(&other_jwt)).await;
    let (status, _) = send(&app, Method::DELETE, &format!("/api/devices/{device_id}"),
      Some(&other_admin_jwt), None).await;
    assert_eq!(status, StatusCode::OK);

    // Its JWT, its admin session and its device token all stop working
    let (status, body) = send(&app, Method::GET, "/api/points", Some(&device_jwt), None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(body["message"], "Access denied: this device was removed");
    let (status, _) = send(&app, Method::GET, "/api/devices", Some(&device_admin_jwt), None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (status, _) = send(&app, Method::POST, "/api/devices/token", Some(&device_token), None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
  }

  #[tokio::test]
  async fn test_rename_device()
  {
    let app = routes::init(crate::state::test().await);
    let (_, admin_jwt) = admin_token(&app, None).await;
    let (device_id, _, _) = pair_device(&app, &admin_jwt, "Phone").await;

    let (status, _) = send(&app, Method::PUT, &format!("/api/devices/{device_id}"), Some(&admin_jwt),
      Some(serde_json::json!({"name": "Kid's phone"}))).await;
    assert_eq!(status, StatusCode::OK);
    let (_, devices) = send(&app, Method::GET, "/api/devices", Some(&admin_jwt), None).await;
    assert_eq!(devices[0]["name"], "Kid's phone");
  }

  #[tokio::test]
  async fn test_pair_wrong_code()
  {
    let app = routes::init(crate::state::test().await);
    let (status, body) = send(&app, Method::POST, "/api/devices/pair", None,
      Some(serde_json::json!({"code": "0000-0000"}))).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(body["message"], "Invalid or expired pairing code");
  }

  #[tokio::test]
  async fn test_non_admin_user_cannot_use_admin_routes()
  {
    let state = crate::state::test().await;
    let user_id = db::user::insert(state.db(), "kiddo", "kiddo@example.com").await.unwrap();
    let creds = auth::hash_password("password123").await.unwrap();
    db::password::insert(state.db(), user_id, &creds.salt, &creds.hash).await.unwrap();

    let app = routes::init(state);
    let (status, body) = send(&app, Method::POST, "/api/login", None,
      Some(serde_json::json!({"handle": "kiddo", "password": "password123"}))).await;
    assert_eq!(status, StatusCode::OK);
    let jwt = body["access_token"].as_str().unwrap();
    let (status, _) = send(&app, Method::GET, "/api/devices", Some(jwt), None).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
  }

  #[tokio::test]
  async fn test_login_upgrades_legacy_password_hash()
  {
    let state = crate::state::test().await;

    // Store the admin password the way older versions did
    let salt = [9u8; 16];
    let mut hash = [0u8; ring::digest::SHA256_OUTPUT_LEN];
    ring::pbkdf2::derive(ring::pbkdf2::PBKDF2_HMAC_SHA256, std::num::NonZeroU32::new(100_000).unwrap(),
      &salt, crate::state::TEST_ADMIN_PASSWORD.as_bytes(), &mut hash);
    sqlx::query("UPDATE password SET salt = ?, hash = ?")
      .bind(base64::encode(salt)).bind(base64::encode(hash)).execute(state.db()).await.unwrap();

    let app = routes::init(state.clone());
    let (status, _) = admin_token(&app, None).await;
    assert_eq!(status, StatusCode::OK);
    let stored: String = sqlx::query_scalar("SELECT hash FROM password").fetch_one(state.db()).await.unwrap();
    assert!(stored.starts_with("$argon2id$"));

    // And the upgraded hash still works
    let (status, _) = admin_token(&app, None).await;
    assert_eq!(status, StatusCode::OK);
  }

  // Send a request with optional cookie, returning status, Set-Cookie and body
  async fn send_cookie(app: &Router, uri: &str, cookie: Option<&str>, body: Option<serde_json::Value>)
    -> (StatusCode, Option<String>, serde_json::Value)
  {
    let mut req = Request::builder().method(Method::POST).uri(uri);
    if let Some(cookie) = cookie {
      req = req.header(header::COOKIE, format!("other=1; oneup_device={cookie}"));
    }
    let req = match body {
      Some(body) => req.header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(serde_json::to_vec(&body).unwrap())).unwrap(),
      None => req.body(Body::empty()).unwrap(),
    };
    let res = app.clone().oneshot(req).await.unwrap();
    let status = res.status();
    let set_cookie = res.headers().get(header::SET_COOKIE).map(|v| v.to_str().unwrap().to_string());
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    (status, set_cookie, serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null))
  }

  // Pull the token value out of a Set-Cookie header
  fn cookie_value(set_cookie: &str) -> String
  {
    set_cookie.split(';').next().unwrap().split_once('=').unwrap().1.to_string()
  }

  #[tokio::test]
  async fn test_browser_pairing_uses_httponly_cookie()
  {
    let app = routes::init(crate::state::test().await);
    let (_, admin_jwt) = admin_token(&app, None).await;
    let (_, code) = send(&app, Method::POST, "/api/devices/pairing-codes", Some(&admin_jwt),
      Some(serde_json::json!({"name": "Wall display"}))).await;

    // Pairing puts the token in a locked-down cookie, not the body
    let (status, set_cookie, body) = send_cookie(&app, "/api/devices/pair", None,
      Some(serde_json::json!({"code": code["code"], "cookie": true}))).await;
    assert_eq!(status, StatusCode::CREATED);
    assert!(body.get("device_token").is_none());
    let set_cookie = set_cookie.unwrap();
    for attr in ["HttpOnly", "Secure", "SameSite=Strict", "Path=/api/devices/token"] {
      assert!(set_cookie.contains(attr), "{attr} missing from {set_cookie}");
    }
    let first = cookie_value(&set_cookie);

    // The exchange reads the cookie and rotates it
    let (status, set_cookie, body) = send_cookie(&app, "/api/devices/token", Some(&first), None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(body["access_token"].is_string());
    assert!(body.get("device_token").is_none());
    let second = cookie_value(&set_cookie.unwrap());
    assert_ne!(first, second);

    let (status, _, _) = send_cookie(&app, "/api/devices/token", Some(&second), None).await;
    assert_eq!(status, StatusCode::OK);

    // Replaying the first cookie is reuse: the device is removed and the cookie cleared
    let (status, set_cookie, _) = send_cookie(&app, "/api/devices/token", Some(&first), None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert!(set_cookie.unwrap().contains("Max-Age=0"));
    let (_, devices) = send(&app, Method::GET, "/api/devices", Some(&admin_jwt), None).await;
    assert_eq!(devices.as_array().unwrap().len(), 0);
  }

  #[tokio::test]
  async fn test_token_without_credentials()
  {
    let app = routes::init(crate::state::test().await);
    let (status, _, _) = send_cookie(&app, "/api/devices/token", None, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
  }
}
