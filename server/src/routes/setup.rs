use std::sync::Arc;
use axum::{extract::State, http::StatusCode, response::{IntoResponse, Response}};
use crate::{db, model, routes::{devices::with_cookie, Json}, state, errors::Error, security::auth};

/// Fewest characters the first admin password may have
const MIN_PASSWORD_LEN: usize = 8;

/// Set up a new server with the one-time key from its log: create the first account, which gets
/// the admin role, and pair the device it's done on
///
/// - POST handler for `/setup`, open to anyone but only until it succeeds once
/// - The reply is the same as for pairing: the device and its token, or the token in a cookie
///   for browsers. The device can then log in with the new account for an admin session.
pub async fn setup(State(state): State<Arc<state::State>>,
  Json(dto): Json<model::SetupRequest>) -> Result<Response, Error>
{
  // Held until done, so concurrent attempts can't both create an admin
  let mut setup_key = state.setup_key().lock().await;
  let Some(key_hash) = setup_key.as_ref() else {
    return Err(Error::http(StatusCode::CONFLICT, "This server is already set up"));
  };
  if auth::hash_secret(&auth::normalize_code(&dto.setup_key)) != *key_hash {
    log::warn!("Setup failed: invalid setup key");
    return Err(Error::http(StatusCode::UNAUTHORIZED, "Invalid setup key"));
  }
  if dto.password.chars().count() < MIN_PASSWORD_LEN {
    return Err(Error::http(StatusCode::UNPROCESSABLE_ENTITY,
      &format!("Password must be at least {MIN_PASSWORD_LEN} characters long")));
  }
  let device_name = dto.device_name.trim();
  if device_name.is_empty() {
    return Err(Error::http(StatusCode::UNPROCESSABLE_ENTITY, "Device name is required"));
  }

  let email = dto.email.clone().unwrap_or_else(|| format!("{}@oneup.local", dto.username));
  let user_id = state::create_admin(state.db(), &dto.username, &email, &dto.password).await?;
  let mut paired = match db::device::create(state.db(), device_name).await {
    Ok(paired) => paired,
    Err(e) => {
      let _ = db::user::delete_by_id(state.db(), user_id).await;
      return Err(e);
    }
  };
  *setup_key = None;
  log::info!("Setup done: admin account [{}] created, setup key used up", dto.username);

  if dto.cookie {
    let token = paired.device_token.take().unwrap_or_default();
    return Ok(with_cookie((StatusCode::CREATED, Json(serde_json::json!(paired))).into_response(), &token));
  }
  Ok((StatusCode::CREATED, Json(serde_json::json!(paired))).into_response())
}

#[cfg(test)]
mod tests
{
  use axum::{body::Body, http::{header, Method, Request, StatusCode}, Router};
  use http_body_util::BodyExt;
  use tower::ServiceExt;
  use crate::{db, model, routes, state, security::auth};

  async fn send(app: &Router, method: Method, uri: &str, bearer: Option<&str>,
    body: Option<serde_json::Value>) -> (StatusCode, serde_json::Value, Option<String>)
  {
    let mut req = Request::builder().method(method).uri(uri)
      .header(header::CONTENT_TYPE, "application/json");
    if let Some(token) = bearer {
      req = req.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let body = body.map(|b| Body::from(b.to_string())).unwrap_or_else(Body::empty);
    let res = app.clone().oneshot(req.body(body).unwrap()).await.unwrap();
    let status = res.status();
    let cookie = res.headers().get(header::SET_COOKIE).map(|v| v.to_str().unwrap().to_string());
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null), cookie)
  }

  fn request(key: &str, username: &str, password: &str) -> serde_json::Value
  {
    serde_json::json!({"setup_key": key, "username": username, "password": password,
      "device_name": "Laptop"})
  }

  #[tokio::test]
  async fn test_setup_creates_admin_and_pairs_device()
  {
    let config = model::Config { auth_required: true, ..model::Config::test() };
    let (state, key) = state::test_new_server(config).await;
    let app = routes::init(state.clone());

    let (_, health, _) = send(&app, Method::GET, "/api/health", None, None).await;
    assert_eq!(health["setup_required"], true);

    // Keys are read like pairing codes: case, spaces and dashes don't matter
    let typed = key.to_lowercase().replace('-', " ");
    let (status, body, _) = send(&app, Method::POST, "/api/setup", None,
      Some(request(&typed, "owner", "correct horse"))).await;
    assert_eq!(status, StatusCode::CREATED);
    assert_eq!(body["device"]["name"], "Laptop");
    assert!(!state.setup_required().await);

    // The first account is the admin
    let user = db::user::fetch_by_handle(state.db(), "owner").await.unwrap();
    assert_eq!(user.email, "owner@oneup.local");
    let roles = db::user::roles(state.db(), user.id).await.unwrap();
    assert_eq!(roles.iter().map(|r| r.name.as_str()).collect::<Vec<_>>(), vec![auth::ADMIN_ROLE]);

    // The device is paired: it gets a device JWT and can log in for an admin session even
    // though AUTH_REQUIRED is on
    let device_token = body["device_token"].as_str().unwrap();
    let (status, exchanged, _) = send(&app, Method::POST, "/api/devices/token", Some(device_token), None).await;
    assert_eq!(status, StatusCode::OK);
    let device_jwt = exchanged["access_token"].as_str().unwrap();
    let (status, login, _) = send(&app, Method::POST, "/api/login", Some(device_jwt),
      Some(serde_json::json!({"handle": "owner", "password": "correct horse"}))).await;
    assert_eq!(status, StatusCode::OK);
    let admin_jwt = login["access_token"].as_str().unwrap();
    let (status, _, _) = send(&app, Method::GET, "/api/devices", Some(admin_jwt), None).await;
    assert_eq!(status, StatusCode::OK);

    let (_, health, _) = send(&app, Method::GET, "/api/health", None, None).await;
    assert_eq!(health["setup_required"], false);
  }

  #[tokio::test]
  async fn test_setup_key_works_once()
  {
    let (state, key) = state::test_new_server(model::Config::test()).await;
    let app = routes::init(state.clone());
    let (status, _, _) = send(&app, Method::POST, "/api/setup", None,
      Some(request(&key, "owner", "password123"))).await;
    assert_eq!(status, StatusCode::CREATED);

    let (status, body, _) = send(&app, Method::POST, "/api/setup", None,
      Some(request(&key, "intruder", "password123"))).await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(body["message"], "This server is already set up");
    assert!(db::user::fetch_by_handle(state.db(), "intruder").await.is_err());
  }

  #[tokio::test]
  async fn test_setup_not_offered_once_users_exist()
  {
    let state = state::test().await;
    let (status, _, _) = send(&routes::init(state), Method::POST, "/api/setup", None,
      Some(request("AAAA-AAAA-AAAA-AAAA-AAAA-AAAA", "owner", "password123"))).await;
    assert_eq!(status, StatusCode::CONFLICT);
  }

  #[tokio::test]
  async fn test_setup_wrong_key()
  {
    let (state, _) = state::test_new_server(model::Config::test()).await;
    let (status, body, _) = send(&routes::init(state.clone()), Method::POST, "/api/setup", None,
      Some(request("AAAA-AAAA-AAAA-AAAA-AAAA-AAAA", "owner", "password123"))).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(body["message"], "Invalid setup key");
    assert!(state.setup_required().await);
    assert!(!db::user::any(state.db()).await.unwrap());
  }

  #[tokio::test]
  async fn test_setup_invalid_input_keeps_key()
  {
    let (state, key) = state::test_new_server(model::Config::test()).await;
    let app = routes::init(state.clone());

    let (status, _, _) = send(&app, Method::POST, "/api/setup", None,
      Some(request(&key, "owner", "short"))).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
    let (status, _, _) = send(&app, Method::POST, "/api/setup", None,
      Some(request(&key, "bad name!", "password123"))).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    // Nothing was created and the key still works
    assert!(!db::user::any(state.db()).await.unwrap());
    assert!(db::device::fetch_all(state.db()).await.unwrap().is_empty());
    let (status, _, _) = send(&app, Method::POST, "/api/setup", None,
      Some(request(&key, "owner", "password123"))).await;
    assert_eq!(status, StatusCode::CREATED);
  }

  #[tokio::test]
  async fn test_setup_browser_gets_cookie()
  {
    let (state, key) = state::test_new_server(model::Config::test()).await;
    let mut body = request(&key, "owner", "password123");
    body["cookie"] = serde_json::json!(true);
    let (status, body, cookie) = send(&routes::init(state), Method::POST, "/api/setup", None, Some(body)).await;
    assert_eq!(status, StatusCode::CREATED);
    assert!(body.get("device_token").is_none());
    assert!(cookie.unwrap().contains("HttpOnly"));
  }
}
