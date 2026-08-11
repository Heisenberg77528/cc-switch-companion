use crate::auth::AuthStore;
use crate::backend::{host_name, RemoteBackend};
use crate::error::AgentError;
use crate::models::*;
use axum::extract::{Path, Request, State};
use axum::http::{header::AUTHORIZATION, HeaderValue, Method, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Extension, Json, Router};
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use tower_http::cors::CorsLayer;
use tower_http::trace::TraceLayer;

#[derive(Clone)]
pub struct ApiState {
    pub backend: Arc<dyn RemoteBackend>,
    pub auth: Arc<AuthStore>,
    pub public_base_url: String,
    pub allow_public_networks: bool,
}

pub fn router(state: ApiState) -> Router {
    let protected = Router::new()
        .route("/api/v1/status", get(status))
        .route("/api/v1/apps", get(apps))
        .route("/api/v1/apps/:app/providers", get(providers))
        .route("/api/v1/apps/:app/current-provider", get(current_provider))
        .route(
            "/api/v1/apps/:app/providers/:provider_id/switch",
            post(switch_provider),
        )
        .route(
            "/api/v1/apps/:app/providers/:provider_id/usage/refresh",
            post(refresh_usage_for_app),
        )
        .route(
            "/api/v1/providers/:provider_id/usage/refresh",
            post(refresh_usage_compat),
        )
        .route(
            "/api/v1/providers/usage/refresh-all",
            post(refresh_all_usage),
        )
        .route("/api/v1/proxy/status", get(proxy_status))
        .route("/api/v1/proxy/start", post(start_proxy))
        .route("/api/v1/proxy/stop", post(stop_proxy))
        .route("/api/v1/apps/:app/failover", get(failover_status))
        .route("/api/v1/apps/:app/failover/enable", post(enable_failover))
        .route("/api/v1/apps/:app/failover/disable", post(disable_failover))
        .route(
            "/api/v1/apps/:app/failover/queue",
            get(failover_queue).put(update_failover_queue),
        )
        .route("/api/v1/apps/:app/failover/events", get(failover_events))
        .route("/api/v1/providers/health", get(provider_health))
        .route("/api/v1/providers/health/check", post(check_all_health))
        .route(
            "/api/v1/apps/:app/providers/:provider_id/health/check",
            post(check_health_for_app),
        )
        .route(
            "/api/v1/providers/:provider_id/health/check",
            post(check_health_compat),
        )
        .route("/api/v1/devices", get(devices))
        .route("/api/v1/devices/current", delete(revoke_current_device))
        .route("/api/v1/devices/others", delete(revoke_other_devices))
        .route("/api/v1/devices/:id", delete(revoke_device))
        .route("/api/v1/pairing/rotate", post(rotate_pairing))
        .route_layer(middleware::from_fn_with_state(state.clone(), require_auth));

    Router::new()
        .route("/healthz", get(healthz))
        .route("/api/v1/pairing/status", get(pairing_status))
        .route("/api/v1/pair", post(pair))
        .merge(protected)
        .layer(
            CorsLayer::new()
                .allow_origin(HeaderValue::from_static("null"))
                .allow_methods([Method::GET, Method::POST, Method::PUT, Method::DELETE])
                .allow_headers([AUTHORIZATION]),
        )
        .layer(TraceLayer::new_for_http())
        .layer(middleware::from_fn_with_state(
            state.clone(),
            private_network_only,
        ))
        .with_state(state)
}

async fn private_network_only(
    State(state): State<ApiState>,
    request: Request,
    next: Next,
) -> Result<Response, AgentError> {
    if state.allow_public_networks {
        return Ok(next.run(request).await);
    }
    if let Some(address) = request
        .extensions()
        .get::<axum::extract::ConnectInfo<SocketAddr>>()
        .map(|value| value.0)
    {
        if !is_private_or_vpn(address.ip()) {
            return Err(AgentError::forbidden(
                "Remote Agent is restricted to local/private networks",
            ));
        }
    }
    Ok(next.run(request).await)
}

fn is_private_or_vpn(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let octets = ip.octets();
            ip.is_private()
                || ip.is_loopback()
                || ip.is_link_local()
                || (octets[0] == 100 && (64..=127).contains(&octets[1]))
        }
        IpAddr::V6(ip) => ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local(),
    }
}

async fn require_auth(
    State(state): State<ApiState>,
    mut request: Request,
    next: Next,
) -> Result<Response, AgentError> {
    let token = request
        .headers()
        .get(AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .ok_or_else(|| AgentError::unauthorized("Missing bearer token"))?;
    let device_id = state.auth.authenticate(token).await?;
    request.extensions_mut().insert(DeviceIdentity(device_id));
    Ok(next.run(request).await)
}

#[derive(Clone)]
struct DeviceIdentity(String);

async fn healthz() -> impl IntoResponse {
    (StatusCode::OK, "ok")
}

async fn pairing_status(State(state): State<ApiState>) -> Json<PairingStatus> {
    let (enabled, expires_at) = state.auth.pairing_status().await;
    Json(PairingStatus {
        pairing_enabled: enabled,
        expires_at,
    })
}

async fn pair(
    State(state): State<ApiState>,
    Json(request): Json<PairRequest>,
) -> Result<Json<PairResponse>, AgentError> {
    state
        .auth
        .pair(
            &request.code,
            &request.device_name,
            request.attempt_id.as_deref(),
            host_name(),
            state.public_base_url.clone(),
        )
        .await
        .map(Json)
}

async fn status(State(state): State<ApiState>) -> Result<Json<SystemStatus>, AgentError> {
    let mut result = state.backend.system_status().await?;
    result.connected_devices = state.auth.device_count().await;
    Ok(Json(result))
}

async fn apps(State(state): State<ApiState>) -> Result<Json<Vec<AppSummary>>, AgentError> {
    state.backend.apps().await.map(Json)
}

async fn providers(
    State(state): State<ApiState>,
    Path(app): Path<String>,
) -> Result<Json<Vec<ProviderSummary>>, AgentError> {
    state.backend.providers(&app).await.map(Json)
}

async fn current_provider(
    State(state): State<ApiState>,
    Path(app): Path<String>,
) -> Result<Json<serde_json::Value>, AgentError> {
    let provider_id = state.backend.current_provider(&app).await?;
    Ok(Json(serde_json::json!({ "providerId": provider_id })))
}

async fn switch_provider(
    State(state): State<ApiState>,
    Path((app, provider_id)): Path<(String, String)>,
) -> Result<Json<SwitchResponse>, AgentError> {
    state
        .backend
        .switch_provider(&app, &provider_id)
        .await
        .map(Json)
}

async fn refresh_usage_for_app(
    State(state): State<ApiState>,
    Path((app, provider_id)): Path<(String, String)>,
) -> Result<Json<UsageSnapshot>, AgentError> {
    state
        .backend
        .refresh_usage(&app, &provider_id)
        .await
        .map(Json)
}

async fn refresh_usage_compat(
    State(state): State<ApiState>,
    Path(provider_id): Path<String>,
    Json(body): Json<serde_json::Value>,
) -> Result<Json<UsageSnapshot>, AgentError> {
    let app = body
        .get("app")
        .and_then(|value| value.as_str())
        .ok_or_else(|| AgentError::bad_request("app_required", "Request body must include app"))?;
    state
        .backend
        .refresh_usage(app, &provider_id)
        .await
        .map(Json)
}

async fn refresh_all_usage(
    State(state): State<ApiState>,
) -> Result<Json<RefreshAllResponse>, AgentError> {
    state.backend.refresh_all_usage().await.map(Json)
}

async fn proxy_status(State(state): State<ApiState>) -> Result<Json<ProxyStatus>, AgentError> {
    state.backend.proxy_status().await.map(Json)
}

async fn start_proxy(State(state): State<ApiState>) -> Result<Json<ProxyStatus>, AgentError> {
    state.backend.start_proxy().await.map(Json)
}

async fn stop_proxy(State(state): State<ApiState>) -> Result<Json<ProxyStatus>, AgentError> {
    state.backend.stop_proxy().await.map(Json)
}

async fn failover_status(
    State(state): State<ApiState>,
    Path(app): Path<String>,
) -> Result<Json<FailoverStatus>, AgentError> {
    state.backend.failover_status(&app).await.map(Json)
}

async fn enable_failover(
    State(state): State<ApiState>,
    Path(app): Path<String>,
    Json(request): Json<FailoverEnableRequest>,
) -> Result<Json<FailoverStatus>, AgentError> {
    state
        .backend
        .set_failover(&app, true, request.enable_with_prerequisites)
        .await
        .map(Json)
}

async fn disable_failover(
    State(state): State<ApiState>,
    Path(app): Path<String>,
) -> Result<Json<FailoverStatus>, AgentError> {
    state
        .backend
        .set_failover(&app, false, false)
        .await
        .map(Json)
}

async fn failover_queue(
    State(state): State<ApiState>,
    Path(app): Path<String>,
) -> Result<Json<Vec<FailoverQueueItem>>, AgentError> {
    state.backend.failover_queue(&app).await.map(Json)
}

async fn update_failover_queue(
    State(state): State<ApiState>,
    Path(app): Path<String>,
    Json(request): Json<QueueUpdateRequest>,
) -> Result<Json<Vec<FailoverQueueItem>>, AgentError> {
    state
        .backend
        .update_failover_queue(&app, request.provider_ids)
        .await
        .map(Json)
}

async fn failover_events(
    State(state): State<ApiState>,
    Path(app): Path<String>,
) -> Result<Json<Vec<FailoverEvent>>, AgentError> {
    state.backend.events(&app).await.map(Json)
}

async fn provider_health(
    State(state): State<ApiState>,
) -> Result<Json<Vec<ProviderSummary>>, AgentError> {
    state.backend.provider_health().await.map(Json)
}

async fn check_all_health(
    State(state): State<ApiState>,
) -> Result<Json<Vec<ProviderSummary>>, AgentError> {
    state.backend.check_all_health().await.map(Json)
}

async fn check_health_for_app(
    State(state): State<ApiState>,
    Path((app, provider_id)): Path<(String, String)>,
) -> Result<Json<HealthSnapshot>, AgentError> {
    state
        .backend
        .check_health(&app, &provider_id)
        .await
        .map(Json)
}

async fn check_health_compat(
    State(state): State<ApiState>,
    Path(provider_id): Path<String>,
    Json(body): Json<serde_json::Value>,
) -> Result<Json<HealthSnapshot>, AgentError> {
    let app = body
        .get("app")
        .and_then(|value| value.as_str())
        .ok_or_else(|| AgentError::bad_request("app_required", "Request body must include app"))?;
    state
        .backend
        .check_health(app, &provider_id)
        .await
        .map(Json)
}

async fn devices(
    State(state): State<ApiState>,
    Extension(identity): Extension<DeviceIdentity>,
) -> Json<Vec<DeviceInfo>> {
    Json(state.auth.list_devices(&identity.0).await)
}

async fn revoke_device(
    State(state): State<ApiState>,
    Extension(identity): Extension<DeviceIdentity>,
    Path(id): Path<String>,
) -> Result<StatusCode, AgentError> {
    state.auth.revoke_other(&identity.0, &id).await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn revoke_current_device(
    State(state): State<ApiState>,
    Extension(identity): Extension<DeviceIdentity>,
) -> Result<StatusCode, AgentError> {
    state.auth.revoke(&identity.0).await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn revoke_other_devices(
    State(state): State<ApiState>,
    Extension(identity): Extension<DeviceIdentity>,
) -> Result<Json<RevokeDevicesResponse>, AgentError> {
    let revoked_count = state.auth.revoke_others(&identity.0).await?;
    Ok(Json(RevokeDevicesResponse { revoked_count }))
}

async fn rotate_pairing(
    State(state): State<ApiState>,
) -> Result<Json<serde_json::Value>, AgentError> {
    let (code, expires_at) = state.auth.rotate_pairing_code().await?;
    Ok(Json(
        serde_json::json!({ "code": code, "expiresAt": expires_at }),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend::MockBackend;
    use axum::body::to_bytes;
    use axum::body::Body;
    use http_body_util::BodyExt;
    use tempfile::tempdir;
    use tower::ServiceExt;

    async fn paired_app() -> (Router, String) {
        let directory = tempdir().expect("tempdir");
        let auth =
            Arc::new(AuthStore::load(directory.path().join("agent.json")).expect("auth store"));
        let (code, _) = auth.pairing_code().await;
        let state = ApiState {
            backend: Arc::new(MockBackend::new()),
            auth,
            public_base_url: "http://127.0.0.1:17890".to_string(),
            allow_public_networks: true,
        };
        let app = router(state);
        let request = Request::builder()
            .method(Method::POST)
            .uri("/api/v1/pair")
            .header("content-type", "application/json")
            .body(Body::from(
                serde_json::to_vec(&PairRequest {
                    code,
                    device_name: "Test iPhone".to_string(),
                    attempt_id: Some("api-test-attempt".to_string()),
                })
                .unwrap(),
            ))
            .unwrap();
        let response = app.clone().oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert!(json.get("baseURL").is_some());
        assert!(json.get("baseUrl").is_none());
        let paired: PairResponse = serde_json::from_slice(&bytes).unwrap();
        (app, paired.token)
    }

    async fn app_with_two_paired_devices() -> (Router, PairResponse, PairResponse) {
        let directory = tempdir().expect("tempdir");
        let auth =
            Arc::new(AuthStore::load(directory.path().join("agent.json")).expect("auth store"));
        let (first_code, _) = auth.pairing_code().await;
        let first = auth
            .pair(
                &first_code,
                "Current iPhone",
                Some("first-device-attempt"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .expect("pair first device");
        let (second_code, _) = auth
            .rotate_pairing_code()
            .await
            .expect("rotate pairing code");
        let second = auth
            .pair(
                &second_code,
                "Other iPhone",
                Some("second-device-attempt"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .expect("pair second device");
        let state = ApiState {
            backend: Arc::new(MockBackend::new()),
            auth,
            public_base_url: "http://127.0.0.1:17890".to_string(),
            allow_public_networks: true,
        };
        (router(state), first, second)
    }

    fn authorized(
        method: Method,
        uri: &str,
        token: &str,
        body: Option<serde_json::Value>,
    ) -> Request {
        let mut builder = Request::builder()
            .method(method)
            .uri(uri)
            .header(AUTHORIZATION, format!("Bearer {token}"));
        let body = match body {
            Some(value) => {
                builder = builder.header("content-type", "application/json");
                Body::from(serde_json::to_vec(&value).unwrap())
            }
            None => Body::empty(),
        };
        builder.body(body).unwrap()
    }

    #[tokio::test]
    async fn rejects_unauthenticated_requests() {
        let directory = tempdir().unwrap();
        let state = ApiState {
            backend: Arc::new(MockBackend::new()),
            auth: Arc::new(AuthStore::load(directory.path().join("agent.json")).unwrap()),
            public_base_url: "http://127.0.0.1:17890".to_string(),
            allow_public_networks: true,
        };
        let response = router(state)
            .oneshot(
                Request::builder()
                    .uri("/api/v1/status")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn device_list_marks_only_the_requesting_device_as_current() {
        let (app, current, other) = app_with_two_paired_devices().await;
        let response = app
            .oneshot(authorized(
                Method::GET,
                "/api/v1/devices",
                &current.token,
                None,
            ))
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let devices: Vec<DeviceInfo> = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(devices.len(), 2);
        assert_eq!(devices.iter().filter(|device| device.is_current).count(), 1);
        assert_eq!(devices[0].id, current.device_id);
        assert!(devices[0].is_current);
        assert_eq!(devices[1].id, other.device_id);
        assert!(!devices[1].is_current);

        let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(json[0]["isCurrent"], true);
        assert!(json[0].get("is_current").is_none());
    }

    #[tokio::test]
    async fn device_revocation_protects_current_device_and_removes_another() {
        let (app, current, other) = app_with_two_paired_devices().await;
        let current_path = format!("/api/v1/devices/{}", current.device_id);
        let current_response = app
            .clone()
            .oneshot(authorized(
                Method::DELETE,
                &current_path,
                &current.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(current_response.status(), StatusCode::CONFLICT);
        let bytes = to_bytes(current_response.into_body(), usize::MAX)
            .await
            .unwrap();
        let error: ApiErrorEnvelope = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(error.error.code, "cannot_revoke_current_device");

        let devices_after_rejected_self_revoke = app
            .clone()
            .oneshot(authorized(
                Method::GET,
                "/api/v1/devices",
                &current.token,
                None,
            ))
            .await
            .unwrap();
        let bytes = to_bytes(devices_after_rejected_self_revoke.into_body(), usize::MAX)
            .await
            .unwrap();
        let devices: Vec<DeviceInfo> = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(devices.len(), 2);

        let other_path = format!("/api/v1/devices/{}", other.device_id);
        let other_response = app
            .clone()
            .oneshot(authorized(
                Method::DELETE,
                &other_path,
                &current.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(other_response.status(), StatusCode::NO_CONTENT);

        let status_response = app
            .clone()
            .oneshot(authorized(
                Method::GET,
                "/api/v1/status",
                &current.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(status_response.status(), StatusCode::OK);
        let bytes = to_bytes(status_response.into_body(), usize::MAX)
            .await
            .unwrap();
        let status: SystemStatus = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(status.connected_devices, 1);

        let revoked_response = app
            .oneshot(authorized(
                Method::GET,
                "/api/v1/status",
                &other.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(revoked_response.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn current_device_endpoint_revokes_the_requesting_authorization() {
        let (app, current, other) = app_with_two_paired_devices().await;
        let response = app
            .clone()
            .oneshot(authorized(
                Method::DELETE,
                "/api/v1/devices/current",
                &current.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NO_CONTENT);

        let revoked_response = app
            .clone()
            .oneshot(authorized(
                Method::GET,
                "/api/v1/status",
                &current.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(revoked_response.status(), StatusCode::UNAUTHORIZED);

        let surviving_response = app
            .oneshot(authorized(
                Method::GET,
                "/api/v1/status",
                &other.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(surviving_response.status(), StatusCode::OK);
        let bytes = to_bytes(surviving_response.into_body(), usize::MAX)
            .await
            .unwrap();
        let status: SystemStatus = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(status.connected_devices, 1);
    }

    #[tokio::test]
    async fn other_devices_endpoint_atomically_keeps_only_the_requesting_device() {
        let (app, current, other) = app_with_two_paired_devices().await;
        let response = app
            .clone()
            .oneshot(authorized(
                Method::DELETE,
                "/api/v1/devices/others",
                &current.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let result: RevokeDevicesResponse = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(result.revoked_count, 1);
        let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(json["revokedCount"], 1);
        assert!(json.get("revoked_count").is_none());

        let devices_response = app
            .clone()
            .oneshot(authorized(
                Method::GET,
                "/api/v1/devices",
                &current.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(devices_response.status(), StatusCode::OK);
        let bytes = to_bytes(devices_response.into_body(), usize::MAX)
            .await
            .unwrap();
        let devices: Vec<DeviceInfo> = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0].id, current.device_id);
        assert!(devices[0].is_current);

        let revoked_response = app
            .oneshot(authorized(
                Method::GET,
                "/api/v1/status",
                &other.token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(revoked_response.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn rate_limits_repeated_invalid_pairing_codes() {
        let directory = tempdir().unwrap();
        let auth = Arc::new(AuthStore::load(directory.path().join("agent.json")).unwrap());
        let (pairing_code, _) = auth.pairing_code().await;
        let invalid_code = if pairing_code == "00000000" {
            "00000001"
        } else {
            "00000000"
        };
        let state = ApiState {
            backend: Arc::new(MockBackend::new()),
            auth,
            public_base_url: "http://127.0.0.1:17890".to_string(),
            allow_public_networks: true,
        };
        let app = router(state);

        for attempt in 1..=6 {
            let request = Request::builder()
                .method(Method::POST)
                .uri("/api/v1/pair")
                .header("content-type", "application/json")
                .body(Body::from(
                    serde_json::to_vec(&PairRequest {
                        code: invalid_code.to_string(),
                        device_name: "Test iPhone".to_string(),
                        attempt_id: Some(format!("invalid-attempt-{attempt}")),
                    })
                    .unwrap(),
                ))
                .unwrap();
            let response = app.clone().oneshot(request).await.unwrap();

            if attempt < 5 {
                assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
            } else {
                assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
                let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
                let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                assert_eq!(json["error"]["code"], "pairing_rate_limited");
                assert_eq!(json["error"]["retryable"], true);
            }
        }
    }

    #[tokio::test]
    async fn exercises_core_remote_api() {
        let (app, token) = paired_app().await;
        let cases = [
            (Method::GET, "/api/v1/status", None),
            (Method::GET, "/api/v1/apps", None),
            (Method::GET, "/api/v1/apps/codex/providers", None),
            (
                Method::POST,
                "/api/v1/apps/codex/providers/demo-b/switch",
                None,
            ),
            (
                Method::POST,
                "/api/v1/apps/codex/providers/demo-b/usage/refresh",
                None,
            ),
            (Method::POST, "/api/v1/proxy/start", None),
            (
                Method::POST,
                "/api/v1/apps/codex/failover/enable",
                Some(serde_json::json!({ "enableWithPrerequisites": true })),
            ),
            (
                Method::PUT,
                "/api/v1/apps/codex/failover/queue",
                Some(serde_json::json!({ "providerIds": ["demo-b", "demo-c"] })),
            ),
            (
                Method::POST,
                "/api/v1/apps/codex/providers/demo-b/health/check",
                None,
            ),
            (Method::POST, "/api/v1/providers/health/check", None),
        ];

        for (method, uri, body) in cases {
            let response = app
                .clone()
                .oneshot(authorized(method, uri, &token, body))
                .await
                .unwrap();
            let status = response.status();
            let body = response.into_body().collect().await.unwrap().to_bytes();
            assert!(
                status.is_success(),
                "{uri} failed with {status}: {}",
                String::from_utf8_lossy(&body)
            );
        }
    }

    #[tokio::test]
    async fn provider_health_capability_uses_camel_case_json() {
        let (app, token) = paired_app().await;
        let response = app
            .oneshot(authorized(
                Method::GET,
                "/api/v1/apps/codex/providers",
                &token,
                None,
            ))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let providers: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        let first = providers
            .as_array()
            .and_then(|providers| providers.first())
            .expect("mock provider");

        assert_eq!(first["supportsHealthCheck"], true);
        assert!(first.get("supports_health_check").is_none());
    }
}
