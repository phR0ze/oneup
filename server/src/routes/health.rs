use std::sync::Arc;
use axum::{extract::State, response::IntoResponse, Json};
use crate::{state, APP_NAME};

/// Report that the server is up, whether apps must pair before using it, and whether it still
/// waits to be set up with its one-time setup key
pub async fn get(State(state): State<Arc<state::State>>) -> impl IntoResponse
{
  Json(serde_json::json!({
    "message": format!("{} API Services", APP_NAME),
    "auth_required": state.config().auth_required,
    "setup_required": state.setup_required().await,
  }))
}

#[cfg(test)]
mod tests
{
  use axum::{
    body::Body,
    http::{Request, Method, StatusCode}
  };
  use http_body_util::BodyExt;
  use tower::ServiceExt;
  use crate::{model, routes, state};

  #[tokio::test]
  async fn test_get_all_users_success() 
  {
    let state = state::test().await;

    let req = Request::builder().method(Method::GET)
      .uri("/api/health")
      .body(Body::empty()).unwrap();
    let res = routes::init(state).oneshot(req).await.unwrap();

    assert_eq!(res.status(), StatusCode::OK);
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    let simple: model::Simple = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(simple.message, "OneUp API Services");
    let health: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(health["auth_required"], false);
    assert_eq!(health["setup_required"], false);
  }
}