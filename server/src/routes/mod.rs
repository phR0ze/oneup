/*!
 * Axum routes and middleware configuration.
 */
use std::{sync::Arc, time::Duration};
use axum::{
  extract::Request, http::header, middleware, response::Response, routing::{get, post, put}, Router
};
use tower_http::{
  cors, trace::TraceLayer, services::ServeDir,
};
use uuid::Uuid;
use http_body_util::BodyExt;

use crate::state;

// Exports
mod health;
mod auth;
mod users;
mod roles;
mod passwords;
mod actions;
mod categories;
mod points;
mod rewards;
mod devices;
mod setup;

/// Configure api routes
pub(crate) fn init(state: Arc::<state::State>) -> Router 
{
  // Static file serving for Flutter web app
  let static_files = Router::new()
    .fallback_service(ServeDir::new(&state.config().web_app_dir));

  // Open to anyone: checking the server, setting up a new one, signing in and pairing a device
  let public_routes = Router::new()
    .route("/api/health", get(health::get))
    .route("/api/setup", post(setup::setup))
    .route("/api/login", post(auth::login))
    .route("/api/devices/pair", post(devices::pair))
    .route("/api/devices/token", post(devices::token));

  // Any paired device (everyone while AUTH_REQUIRED is off): reading, and adding points and rewards
  let contributor_routes = Router::new()
    .route("/api/actions", get(actions::get).post(actions::create))
    .route("/api/actions/{opt}", get(actions::get_by_id))
    .route("/api/categories", get(categories::get))
    .route("/api/categories/{opt}", get(categories::get_by_id))
    .route("/api/roles", get(roles::get))
    .route("/api/roles/{opt}", get(roles::get_by_id))
    .route("/api/points", get(points::get).post(points::create))
    .route("/api/points/{opt}", get(points::get_by_id).put(points::update_by_id).delete(points::delete_by_id))
    .route("/api/points/sum", get(points::sum))
    .route("/api/rewards", get(rewards::get).post(rewards::create))
    .route("/api/rewards/sum", get(rewards::sum))
    .route("/api/rewards/{opt}", get(rewards::get_by_id).put(rewards::update_by_id).delete(rewards::delete_by_id))
    .route("/api/users",get(users::get))
    .route("/api/users/{opt}", get(users::get_by_id))
    .route("/api/users/{opt}/roles", get(users::get_roles))
    .layer(middleware::from_fn_with_state(state.clone(), auth::contributor));

  // Admin password required: managing users, roles, categories, actions and devices
  let admin_routes = Router::new()
    .route("/api/users", post(users::create))
    .route("/api/users/{opt}", put(users::update_by_id).delete(users::delete_by_id))
    .route("/api/passwords", get(passwords::get).post(passwords::create))
    .route("/api/passwords/{opt}", get(passwords::get_by_id).delete(passwords::delete_by_id))
    .route("/api/roles", post(roles::create))
    .route("/api/roles/{opt}", put(roles::update_by_id).delete(roles::delete_by_id))
    .route("/api/categories", post(categories::create))
    .route("/api/categories/{opt}", put(categories::update_by_id).delete(categories::delete_by_id))
    .route("/api/actions/{opt}", put(actions::update_by_id).delete(actions::delete_by_id))
    .route("/api/devices", get(devices::get))
    .route("/api/devices/{opt}", put(devices::update_by_id).delete(devices::delete_by_id))
    .route("/api/devices/pairing-codes", post(devices::create_pairing_code))
    .layer(middleware::from_fn_with_state(state.clone(), auth::admin));

  // Merge all routers into the final router
  Router::new()
    .merge(static_files)
    .merge(public_routes)
    .merge(contributor_routes)
    .merge(admin_routes)

    // Allow cross-origin requests only from the configured origins, e.g. the Flutter dev server
    .layer(cors(&state.config().cors_origins))

    // Add custom middleware to log request and response bodies on debug level
    .layer(middleware::from_fn(log_bodies_on_debug))

    // Add the tracing layer for observability
    .layer(TraceLayer::new_for_http()

      // Wrapping request with span information     
      .make_span_with(|request: &Request| {
        let method = request.method();
        let uri = request.uri().path();
        let request_id = Uuid::new_v4().simple().to_string()[..8].to_string();
        tracing::info_span!("request", id = %request_id, method = %method, uri = %uri)
      })
      .on_request(|request: &Request, _span: &tracing::Span| {
        tracing::info!("Started: {} {}", request.method(), request.uri());
      })
      .on_response(|response: &Response, latency: Duration, _span: &tracing::Span| {
        let length = response.headers().get(header::CONTENT_LENGTH)
          .and_then(|v| v.to_str().ok())
          .and_then(|v| v.parse::<usize>().ok())
          .unwrap_or(0);
        tracing::info!("Response: {}, len: {}, in {:?}", response.status(), length, latency);
      })
    )
    // Add the state layer to access application state
    .with_state(state)
}

// CORS for the configured comma-separated origins, `*` for any; none leaves the API same-origin only
// - Credentials are allowed so the browser device cookie works from e.g. the Flutter dev server.
//   The cookie is SameSite=Strict, so other sites still can't use it.
// - With credentials the CORS spec forbids wildcards, so origins, methods and headers are echoed
fn cors(origins: &str) -> cors::CorsLayer
{
  let origins: Vec<&str> = origins.split(',').map(str::trim).filter(|o| !o.is_empty()).collect();
  let allow_origin = if origins.contains(&"*") {
    cors::AllowOrigin::mirror_request()
  } else {
    cors::AllowOrigin::list(origins.iter().filter_map(|o| o.parse::<header::HeaderValue>().ok()))
  };
  cors::CorsLayer::new()
    .allow_origin(allow_origin)
    .allow_methods(cors::AllowMethods::mirror_request())
    .allow_headers(cors::AllowHeaders::mirror_request())
    .allow_credentials(true)
}

// -------------------------------------------------------------------------------------------------
// Custom middleware to log request and response bodies on debug level
// -------------------------------------------------------------------------------------------------

// Endpoints whose bodies carry secrets (passwords, password hashes, device tokens, JWTs, pairing
// codes, the setup key) and are never logged, whatever the log level
const SENSITIVE_PATHS: &[&str] = &["/api/setup", "/api/login", "/api/passwords",
  "/api/devices/pair", "/api/devices/token", "/api/devices/pairing-codes"];

// Whether the path is, or is below, one of the sensitive endpoints
fn is_sensitive(path: &str) -> bool
{
  SENSITIVE_PATHS.iter().any(|p| path == *p || path.starts_with(&format!("{p}/")))
}

async fn log_bodies_on_debug(request: Request, next: middleware::Next) -> Response {
  if is_sensitive(request.uri().path()) {
    tracing::debug!("Bodies not logged for sensitive endpoint");
    return next.run(request).await;
  }

  // Log request body if present
  if tracing::enabled!(tracing::Level::DEBUG) {
    let (parts, body) = request.into_parts();
    let bytes = match body.collect().await {
      Ok(collected) => collected.to_bytes(),
      Err(_) => {
        tracing::debug!("Failed to collect request body");
        let request = Request::from_parts(parts, axum::body::Body::empty());
        let response = next.run(request).await;
        return response;
      }
    };
    
    if !bytes.is_empty() {
      if let Ok(json) = serde_json::from_slice::<serde_json::Value>(&bytes) {
        tracing::debug!("Request body: {}", json);
      } else {
        tracing::debug!("Request body (non-JSON): {} bytes", bytes.len());
      }
    }
    
    let request = Request::from_parts(parts, bytes.into());
    let response = next.run(request).await;
    
    // Log response body if present
    let (parts, body) = response.into_parts();
    let bytes = match body.collect().await {
      Ok(collected) => collected.to_bytes(),
      Err(_) => {
        tracing::debug!("Failed to collect response body");
        return Response::from_parts(parts, axum::body::Body::empty());
      }
    };
    
    if !bytes.is_empty() {
      if let Ok(json) = serde_json::from_slice::<serde_json::Value>(&bytes) {
        tracing::debug!("Response body: {}", json);
      } else {
        tracing::debug!("Response body (non-JSON): {} bytes", bytes.len());
      }
    }
    
    Response::from_parts(parts, bytes.into())
  } else {
    next.run(request).await
  }
}

// -------------------------------------------------------------------------------------------------
// Custom rejection for JSON payloads so that we can return a consistent error response whether it
// was generated by an extractor early on or by application code during the handling of the request.
// -------------------------------------------------------------------------------------------------

// Converts into an `errors::Error` in the extraction rejection path
#[derive(axum::extract::FromRequest)]
#[from_request(via(axum::Json), rejection(crate::errors::Error))]
pub struct Json<T>(T);

// Converts to `IntoResponse` in the positve extraction path
impl<T: serde::Serialize> axum::response::IntoResponse for Json<T> 
{
  fn into_response(self) -> axum::response::Response 
  {
    let Self(value) = self;
    axum::Json(value).into_response()
  }
}

#[cfg(test)]
mod tests 
{
  use super::*;
  use axum::{
    body::Body, http::{header, Method, Request, StatusCode},
  };
  use http_body_util::BodyExt;
  use tower::ServiceExt;
  use crate::{db, model, state};

  // Helper test function to login as the admin user
  pub async fn login_as_admin(state: Arc<state::State>) -> (model::User, String)
  {
    let req = Request::builder().method(Method::POST)
      .uri("/api/login")
      .header(header::CONTENT_TYPE, "application/json")
      .body(Body::from(serde_json::to_vec(&serde_json::json!(
        model::LoginRequest { handle: state::TEST_ADMIN_USERNAME.to_string(), password: state::TEST_ADMIN_PASSWORD.to_string() }
      )).unwrap())).unwrap();
    let res = init(state.clone()).oneshot(req).await.unwrap();

    // Validate the response and return then admin user and access token
    assert_eq!(res.status(), StatusCode::OK);
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    let login_response: model::LoginResponse = serde_json::from_slice(&bytes).unwrap();

    let admin_user = db::user::fetch_by_handle(state.db(), state::TEST_ADMIN_USERNAME).await.unwrap();
    (admin_user, login_response.access_token)
  }

  #[tokio::test]
  async fn test_cors_any_origin_allows_credentials()
  {
    let state = state::test().await;
    let config = model::Config { cors_origins: "*".to_string(), ..state.config().clone() };
    let app = init(Arc::new(state::State::new(config, state.db().clone())));

    let req = Request::builder().method(Method::OPTIONS).uri("/api/devices/token")
      .header(header::ORIGIN, "http://localhost:5555")
      .header(header::ACCESS_CONTROL_REQUEST_METHOD, "POST")
      .body(Body::empty()).unwrap();
    let res = app.oneshot(req).await.unwrap();
    let headers = res.headers();
    assert_eq!(headers[header::ACCESS_CONTROL_ALLOW_ORIGIN], "http://localhost:5555");
    assert_eq!(headers[header::ACCESS_CONTROL_ALLOW_CREDENTIALS], "true");
  }

  #[tokio::test]
  async fn test_cors_default_is_same_origin_only()
  {
    let req = Request::builder().method(Method::OPTIONS).uri("/api/devices/token")
      .header(header::ORIGIN, "https://evil.example.com")
      .header(header::ACCESS_CONTROL_REQUEST_METHOD, "POST")
      .body(Body::empty()).unwrap();
    let res = init(state::test().await).oneshot(req).await.unwrap();
    assert!(res.headers().get(header::ACCESS_CONTROL_ALLOW_ORIGIN).is_none());
  }

  #[test]
  fn test_is_sensitive()
  {
    for path in ["/api/setup", "/api/login", "/api/passwords", "/api/passwords/3", "/api/devices/pair",
      "/api/devices/token", "/api/devices/pairing-codes"]
    {
      assert!(is_sensitive(path), "{path}");
    }
    for path in ["/api/devices", "/api/devices/3", "/api/points", "/api/loginx", "/api/devices/pairing"] {
      assert!(!is_sensitive(path), "{path}");
    }
  }
}
