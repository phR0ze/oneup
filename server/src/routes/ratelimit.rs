/*!
 * Rate limits for the public endpoints that check secrets. Each client address gets its own
 * budget per group of routes:
 * - Setup, login and pairing check guessable secrets (passwords, 40-bit pairing codes) and hash
 *   passwords, so all clients together also share a global budget, which bounds guessing spread
 *   over many addresses
 * - The device token exchange checks 256-bit tokens that can't be guessed and costs no password
 *   hash, so it's limited per client only. A global budget there would let anyone with enough
 *   addresses (e.g. one IPv6 /48) stop every device from renewing its JWT.
 */
use std::{
  net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr}, sync::Arc, time::Duration,
};
use axum::{
  extract::ConnectInfo, http::{HeaderMap, Request, StatusCode}, response::{IntoResponse, Response},
  Router,
};
use tower_governor::{
  governor::GovernorConfigBuilder, key_extractor::{GlobalKeyExtractor, KeyExtractor},
  GovernorError, GovernorLayer,
};

use crate::{errors::Error, state};

/// A rate limit budget for a group of routes
pub(crate) struct Budget
{
  /// Requests a client may make at once
  burst: u32,
  /// Time for a client to earn one more request
  period: Duration,
  /// Budget shared by all clients together, if any, as (burst, period)
  global: Option<(u32, Duration)>,
}

/// Setup, login and pairing: 10 a minute per client in bursts of up to 10, and 30 a minute in
/// bursts of up to 30 for all clients together
pub(crate) const GUESSABLE: Budget = Budget {
  burst: 10,
  period: Duration::from_secs(6),
  global: Some((30, Duration::from_secs(2))),
};

/// Device token exchange: 20 a minute per client in bursts of up to 20, enough for every device
/// of a household behind one address, and no global budget
pub(crate) const TOKEN_EXCHANGE: Budget = Budget {
  burst: 20,
  period: Duration::from_secs(3),
  global: None,
};

// Zero bursts or periods would make the limiter config invalid
const _: () = {
  let budgets = [GUESSABLE, TOKEN_EXCHANGE];
  let mut i = 0;
  while i < budgets.len() {
    assert!(budgets[i].burst > 0 && !budgets[i].period.is_zero());
    if let Some((burst, period)) = budgets[i].global {
      assert!(burst > 0 && !period.is_zero());
    }
    i += 1;
  }
};

// How often clients that are back to a full budget are forgotten, so memory doesn't grow with
// every address ever seen
const FORGET_INTERVAL: Duration = Duration::from_secs(60);

/// Rate limit every route of the router with its own instance of the budget
///
/// - ***trust_proxy*** identifies clients by the address their reverse proxy appended to
///   `X-Forwarded-For` rather than by the connecting address
pub(crate) fn limit(router: Router<Arc<state::State>>, budget: &Budget, trust_proxy: bool)
  -> Router<Arc<state::State>>
{
  let per_client = Arc::new(GovernorConfigBuilder::default()
    .period(budget.period).burst_size(budget.burst)
    .key_extractor(ClientKey { trust_proxy })
    .finish().expect("per-client rate limit is non-zero"));

  // Forget idle clients until the router is dropped
  let limiter = Arc::downgrade(per_client.limiter());
  if let Ok(runtime) = tokio::runtime::Handle::try_current() {
    runtime.spawn(async move {
      let mut interval = tokio::time::interval(FORGET_INTERVAL);
      loop {
        interval.tick().await;
        let Some(limiter) = limiter.upgrade() else { break };
        limiter.retain_recent();
        limiter.shrink_to_fit();
      }
    });
  }

  // The per-client limit is checked first (outermost), so a client over its own budget doesn't
  // use up the global one
  let router = match budget.global {
    Some((burst, period)) => router.layer(GovernorLayer::new(GovernorConfigBuilder::default()
      .period(period).burst_size(burst)
      .key_extractor(GlobalKeyExtractor)
      .finish().expect("global rate limit is non-zero")).error_handler(rejected)),
    None => router,
  };
  router.layer(GovernorLayer::new(per_client).error_handler(rejected))
}

// Reply to a rate limited request with the usual JSON error and its Retry-After header
fn rejected(e: GovernorError) -> Response
{
  match e {
    GovernorError::TooManyRequests { wait_time, headers } => {
      log::debug!("Rate limited, retry in {wait_time}s");
      let msg = format!("Too many attempts, try again in {} seconds", wait_time.max(1));
      let mut res = Error::http(StatusCode::TOO_MANY_REQUESTS, &msg).into_response();
      if let Some(headers) = headers {
        res.headers_mut().extend(headers);
      }
      res
    },
    _ => Error::http(StatusCode::INTERNAL_SERVER_ERROR, "Rate limiting failed").into_response(),
  }
}

/// Identifies the client a request comes from for rate limiting
///
/// - The connecting address, or with ***trust_proxy*** the last `X-Forwarded-For` address, i.e.
///   the one the reverse proxy itself appended; earlier ones come from the client and can be faked
/// - IPv6 clients are grouped by their /64, since one client usually has a whole /64 to pick from
/// - Requests without a known address (only when the server isn't started with connect info, as
///   in tests) share a single budget
#[derive(Clone)]
struct ClientKey
{
  trust_proxy: bool,
}

impl KeyExtractor for ClientKey
{
  type Key = IpAddr;

  fn extract<T>(&self, req: &Request<T>) -> Result<Self::Key, GovernorError>
  {
    let forwarded = self.trust_proxy.then(|| last_forwarded_for(req.headers())).flatten();
    let peer = req.extensions().get::<ConnectInfo<SocketAddr>>().map(|info| info.0.ip());
    Ok(client_key(forwarded.or(peer).unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED))))
  }
}

// The last address of the last `X-Forwarded-For` header
fn last_forwarded_for(headers: &HeaderMap) -> Option<IpAddr>
{
  headers.get_all("x-forwarded-for").iter().last()?
    .to_str().ok()?
    .rsplit(',').next()?
    .trim().parse().ok()
}

// IPv4 addresses as they are, IPv4-mapped IPv6 addresses as IPv4, other IPv6 addresses cut to /64
fn client_key(ip: IpAddr) -> IpAddr
{
  match ip {
    IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
      Some(v4) => IpAddr::V4(v4),
      None => IpAddr::V6(Ipv6Addr::from(u128::from(v6) & !u128::from(u64::MAX))),
    },
    v4 => v4,
  }
}

#[cfg(test)]
mod tests
{
  use super::*;
  use axum::{body::Body, http::{header, Method}, routing::post};
  use http_body_util::BodyExt;
  use tower::ServiceExt;
  use crate::routes;

  fn request(peer: Option<&str>, forwarded: Option<&str>) -> Request<Body>
  {
    let mut req = Request::builder().method(Method::POST).uri("/api/login")
      .header(header::CONTENT_TYPE, "application/json");
    if let Some(forwarded) = forwarded {
      req = req.header("x-forwarded-for", forwarded);
    }
    let mut req = req.body(Body::from(r#"{"handle":"nobody","password":"wrongpassword"}"#)).unwrap();
    if let Some(peer) = peer {
      req.extensions_mut().insert(ConnectInfo(SocketAddr::new(peer.parse().unwrap(), 50000)));
    }
    req
  }

  fn key(trust_proxy: bool, req: &Request<Body>) -> IpAddr
  {
    ClientKey { trust_proxy }.extract(req).unwrap()
  }

  #[tokio::test]
  async fn test_login_is_rate_limited_per_client()
  {
    let app = routes::init(state::test().await);

    for _ in 0..GUESSABLE.burst {
      let res = app.clone().oneshot(request(Some("192.0.2.1"), None)).await.unwrap();
      assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
    }
    let res = app.clone().oneshot(request(Some("192.0.2.1"), None)).await.unwrap();
    assert_eq!(res.status(), StatusCode::TOO_MANY_REQUESTS);
    assert!(res.headers().contains_key(axum::http::header::RETRY_AFTER));
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    let body: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert!(body["message"].as_str().unwrap().starts_with("Too many attempts"));

    // Another client still gets through
    let res = app.clone().oneshot(request(Some("192.0.2.2"), None)).await.unwrap();
    assert_eq!(res.status(), StatusCode::UNAUTHORIZED);

    // Routes that don't check secrets aren't limited
    let req = Request::builder().uri("/api/health")
      .extension(ConnectInfo(SocketAddr::new("192.0.2.1".parse().unwrap(), 50000)))
      .body(Body::empty()).unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), StatusCode::OK);
  }

  // Router with one always-OK route at `path`, limited with the budget
  async fn limited(path: &str, budget: &Budget) -> Router
  {
    limit(Router::new().route(path, post(|| async { StatusCode::OK })), budget, false)
      .with_state(state::test().await)
  }

  fn post_from(path: &str, peer: &str) -> Request<Body>
  {
    Request::builder().method(Method::POST).uri(path)
      .extension(ConnectInfo(SocketAddr::new(peer.parse().unwrap(), 50000)))
      .body(Body::empty()).unwrap()
  }

  #[tokio::test]
  async fn test_global_limit_applies_across_clients()
  {
    let app = limited("/api/login", &GUESSABLE).await;
    let (global_burst, _) = GUESSABLE.global.unwrap();

    for i in 0..global_burst {
      let res = app.clone().oneshot(post_from("/api/login", &format!("198.51.100.{i}"))).await.unwrap();
      assert_eq!(res.status(), StatusCode::OK);
    }
    let res = app.clone().oneshot(post_from("/api/login", "203.0.113.1")).await.unwrap();
    assert_eq!(res.status(), StatusCode::TOO_MANY_REQUESTS);
  }

  #[tokio::test]
  async fn test_token_exchange_has_no_global_limit()
  {
    let app = limited("/api/devices/token", &TOKEN_EXCHANGE).await;

    // Far more clients than any global budget, e.g. the /64s of one IPv6 /48
    for i in 0..200u32 {
      let peer = format!("2001:db8:1:{i:x}::1");
      let res = app.clone().oneshot(post_from("/api/devices/token", &peer)).await.unwrap();
      assert_eq!(res.status(), StatusCode::OK, "{peer}");
    }

    // Each client is still limited on its own
    for _ in 0..TOKEN_EXCHANGE.burst {
      let res = app.clone().oneshot(post_from("/api/devices/token", "192.0.2.1")).await.unwrap();
      assert_eq!(res.status(), StatusCode::OK);
    }
    let res = app.clone().oneshot(post_from("/api/devices/token", "192.0.2.1")).await.unwrap();
    assert_eq!(res.status(), StatusCode::TOO_MANY_REQUESTS);
  }

  #[tokio::test]
  async fn test_failed_logins_dont_use_up_token_exchange()
  {
    let app = routes::init(state::test().await);

    // Use up the client's login budget
    for _ in 0..=GUESSABLE.burst {
      app.clone().oneshot(request(Some("192.0.2.1"), None)).await.unwrap();
    }
    let res = app.clone().oneshot(request(Some("192.0.2.1"), None)).await.unwrap();
    assert_eq!(res.status(), StatusCode::TOO_MANY_REQUESTS);

    // The same client can still exchange its device token (no token here, so it's refused, but
    // not rate limited)
    let res = app.clone().oneshot(post_from("/api/devices/token", "192.0.2.1")).await.unwrap();
    assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
  }

  #[test]
  fn test_client_key_ignores_forwarded_for_unless_trusted()
  {
    let req = request(Some("10.0.0.2"), Some("192.0.2.9"));
    assert_eq!(key(false, &req), "10.0.0.2".parse::<IpAddr>().unwrap());
    assert_eq!(key(true, &req), "192.0.2.9".parse::<IpAddr>().unwrap());
  }

  #[test]
  fn test_client_key_uses_the_address_the_proxy_appended()
  {
    let req = request(Some("10.0.0.2"), Some("203.0.113.66, 192.0.2.9"));
    assert_eq!(key(true, &req), "192.0.2.9".parse::<IpAddr>().unwrap());

    // Unparsable or missing headers fall back to the connecting address
    let req = request(Some("10.0.0.2"), Some("unknown"));
    assert_eq!(key(true, &req), "10.0.0.2".parse::<IpAddr>().unwrap());
    let req = request(Some("10.0.0.2"), None);
    assert_eq!(key(true, &req), "10.0.0.2".parse::<IpAddr>().unwrap());
    let req = request(None, None);
    assert_eq!(key(true, &req), IpAddr::V4(Ipv4Addr::UNSPECIFIED));
  }

  #[test]
  fn test_client_key_groups_ipv6_by_64()
  {
    let a = request(Some("2001:db8:1:2:aaaa::1"), None);
    let b = request(Some("2001:db8:1:2:bbbb::2"), None);
    let c = request(Some("2001:db8:1:3::1"), None);
    assert_eq!(key(false, &a), "2001:db8:1:2::".parse::<IpAddr>().unwrap());
    assert_eq!(key(false, &a), key(false, &b));
    assert_ne!(key(false, &a), key(false, &c));

    let mapped = request(Some("::ffff:192.0.2.1"), None);
    assert_eq!(key(false, &mapped), "192.0.2.1".parse::<IpAddr>().unwrap());
  }
}
