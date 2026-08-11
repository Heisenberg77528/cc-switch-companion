use crate::error::AgentError;
use crate::models::*;
use async_trait::async_trait;
use cc_switch_lib::{
    check_provider_reachability, provider_supports_reachability_check,
    query_provider_usage_for_remote, set_auto_failover_for_remote,
    update_failover_queue_for_remote, AppState, AppType, Database, HealthStatus,
    ProviderHealth as CcProviderHealth, ProviderService, ProxyConfig as CcProxyConfig,
    ProxyStatus as CcProxyStatus, CC_SWITCH_VERSION,
};
use chrono::Utc;
use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, SocketAddr};
use std::str::FromStr;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::RwLock;
use url::Url;
use uuid::Uuid;

const PROXY_PROBE_TIMEOUT: Duration = Duration::from_millis(750);
const PROXY_PROBE_RETRY_DELAY: Duration = Duration::from_millis(100);
const PROXY_PROBE_ATTEMPTS: usize = 2;
const REMOTE_EVENTS_SETTING_KEY: &str = "cc_switch_remote_events_v1";

#[async_trait]
pub trait RemoteBackend: Send + Sync {
    async fn system_status(&self) -> Result<SystemStatus, AgentError>;
    async fn apps(&self) -> Result<Vec<AppSummary>, AgentError>;
    async fn providers(&self, app: &str) -> Result<Vec<ProviderSummary>, AgentError>;
    async fn current_provider(&self, app: &str) -> Result<String, AgentError>;
    async fn switch_provider(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<SwitchResponse, AgentError>;
    async fn refresh_usage(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<UsageSnapshot, AgentError>;
    async fn refresh_all_usage(&self) -> Result<RefreshAllResponse, AgentError>;
    async fn proxy_status(&self) -> Result<ProxyStatus, AgentError>;
    async fn start_proxy(&self) -> Result<ProxyStatus, AgentError>;
    async fn stop_proxy(&self) -> Result<ProxyStatus, AgentError>;
    async fn failover_status(&self, app: &str) -> Result<FailoverStatus, AgentError>;
    async fn set_failover(
        &self,
        app: &str,
        enabled: bool,
        with_prerequisites: bool,
    ) -> Result<FailoverStatus, AgentError>;
    async fn failover_queue(&self, app: &str) -> Result<Vec<FailoverQueueItem>, AgentError>;
    async fn update_failover_queue(
        &self,
        app: &str,
        provider_ids: Vec<String>,
    ) -> Result<Vec<FailoverQueueItem>, AgentError>;
    async fn provider_health(&self) -> Result<Vec<ProviderSummary>, AgentError>;
    async fn check_health(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<HealthSnapshot, AgentError>;
    async fn check_all_health(&self) -> Result<Vec<ProviderSummary>, AgentError>;
    async fn events(&self, app: &str) -> Result<Vec<FailoverEvent>, AgentError>;
}

pub struct RealBackend {
    state: Arc<AppState>,
    started: Instant,
    proxy_probe_client: reqwest::Client,
    usage_cache: RwLock<HashMap<(String, String), UsageSnapshot>>,
    health_cache: RwLock<HashMap<(String, String), HealthSnapshot>>,
    events: RwLock<VecDeque<FailoverEvent>>,
}

impl RealBackend {
    pub fn open() -> Result<Self, AgentError> {
        let database = Database::init().map_err(|error| AgentError::backend(error.to_string()))?;
        let events = load_persisted_events(&database);
        let proxy_probe_client = reqwest::Client::builder()
            .connect_timeout(PROXY_PROBE_TIMEOUT)
            .timeout(PROXY_PROBE_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .build()
            .map_err(|error| {
                AgentError::internal(format!("Failed to create local proxy probe: {error}"))
            })?;
        Ok(Self {
            state: Arc::new(AppState::new(Arc::new(database))),
            started: Instant::now(),
            proxy_probe_client,
            usage_cache: RwLock::new(HashMap::new()),
            health_cache: RwLock::new(HashMap::new()),
            events: RwLock::new(events),
        })
    }

    fn parse_app(app: &str) -> Result<AppType, AgentError> {
        AppType::from_str(app).map_err(|_| {
            AgentError::bad_request("unsupported_app", format!("Unsupported app: {app}"))
        })
    }

    fn app_summary(app: AppType) -> AppSummary {
        let supports_switching = !app.is_additive_mode();
        let supports_proxy = matches!(
            app,
            AppType::Claude | AppType::Codex | AppType::Gemini | AppType::GrokBuild
        );
        AppSummary {
            id: app.as_str().to_string(),
            name: display_app_name(&app).to_string(),
            supports_switching,
            supports_proxy,
            supports_failover: supports_proxy,
        }
    }

    async fn provider_summary(
        &self,
        app: &AppType,
        provider: &cc_switch_lib::Provider,
        current: &str,
    ) -> ProviderSummary {
        let key = (app.as_str().to_string(), provider.id.clone());
        let usage = self
            .usage_cache
            .read()
            .await
            .get(&key)
            .cloned()
            .unwrap_or_default();
        let cached_health = self.health_cache.read().await.get(&key).cloned();
        let health = match cached_health {
            Some(value) => value,
            None => match self
                .state
                .db
                .get_provider_health(&provider.id, app.as_str())
                .await
            {
                Ok(passive) => passive_health_snapshot(passive),
                Err(_) => HealthSnapshot::default(),
            },
        };
        ProviderSummary {
            id: provider.id.clone(),
            name: provider.name.clone(),
            provider_type: provider
                .meta
                .as_ref()
                .and_then(|meta| meta.provider_type.clone())
                .or_else(|| provider.category.clone())
                .unwrap_or_else(|| "custom".to_string()),
            supports_health_check: provider_supports_reachability_check(provider),
            enabled: true,
            active: current == provider.id,
            notes: provider.notes.clone(),
            usage,
            health,
        }
    }

    async fn push_event(&self, event: FailoverEvent) {
        let snapshot = {
            let mut events = self.events.write().await;
            events.push_front(event);
            events.truncate(100);
            events.iter().cloned().collect::<Vec<_>>()
        };
        match serde_json::to_string(&snapshot) {
            Ok(json) => {
                if let Err(error) = self.state.db.set_setting(REMOTE_EVENTS_SETTING_KEY, &json) {
                    tracing::warn!(%error, "failed to persist remote activity");
                }
            }
            Err(error) => tracing::warn!(%error, "failed to encode remote activity"),
        }
    }
}

#[async_trait]
impl RemoteBackend for RealBackend {
    async fn system_status(&self) -> Result<SystemStatus, AgentError> {
        let proxy = self.proxy_status().await?;
        let takeover = self
            .state
            .proxy_service
            .get_takeover_status()
            .await
            .map_err(AgentError::backend)?;
        let mut connected_apps = Vec::new();
        for app in AppType::all().filter(|app| !matches!(app, AppType::ClaudeDesktop)) {
            let current = ProviderService::current(&self.state, app.clone())
                .ok()
                .filter(|value| !value.is_empty());
            connected_apps.push(ConnectedApp {
                id: app.as_str().to_string(),
                name: display_app_name(&app).to_string(),
                current_provider_id: current,
            });
        }
        Ok(SystemStatus {
            cc_switch_version: CC_SWITCH_VERSION.to_string(),
            agent_version: env!("CARGO_PKG_VERSION").to_string(),
            host_name: host_name(),
            uptime_seconds: self.started.elapsed().as_secs(),
            proxy,
            takeover_active: takeover.claude
                || takeover.codex
                || takeover.gemini
                || takeover.grokbuild,
            connected_devices: 0,
            connected_apps,
        })
    }

    async fn apps(&self) -> Result<Vec<AppSummary>, AgentError> {
        Ok(AppType::all().map(Self::app_summary).collect())
    }

    async fn providers(&self, app: &str) -> Result<Vec<ProviderSummary>, AgentError> {
        let app_type = Self::parse_app(app)?;
        let current = ProviderService::current(&self.state, app_type.clone())
            .map_err(|error| AgentError::backend(error.to_string()))?;
        let providers = ProviderService::list(&self.state, app_type.clone())
            .map_err(|error| AgentError::backend(error.to_string()))?;
        let mut output = Vec::with_capacity(providers.len());
        for provider in providers.values() {
            output.push(self.provider_summary(&app_type, provider, &current).await);
        }
        Ok(output)
    }

    async fn current_provider(&self, app: &str) -> Result<String, AgentError> {
        let app_type = Self::parse_app(app)?;
        ProviderService::current(&self.state, app_type)
            .map_err(|error| AgentError::backend(error.to_string()))
    }

    async fn switch_provider(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<SwitchResponse, AgentError> {
        let app_type = Self::parse_app(app)?;
        if app_type.is_additive_mode() {
            return Err(AgentError::conflict(
                "switch_unsupported",
                "This app uses additive provider configuration",
            ));
        }
        let previous = ProviderService::current(&self.state, app_type.clone())
            .map_err(|error| AgentError::backend(error.to_string()))?;
        ProviderService::switch(&self.state, app_type, provider_id)
            .map_err(|error| AgentError::backend(error.to_string()))?;
        let timestamp = Utc::now().to_rfc3339();
        self.push_event(FailoverEvent {
            id: Uuid::new_v4().to_string(),
            timestamp: timestamp.clone(),
            app: app.to_string(),
            from_provider: (!previous.is_empty()).then_some(previous.clone()),
            to_provider: Some(provider_id.to_string()),
            reason: "Remote provider switch".to_string(),
            retries: 0,
            result: "Success".to_string(),
        })
        .await;
        Ok(SwitchResponse {
            success: true,
            previous_provider: (!previous.is_empty()).then_some(previous),
            current_provider: provider_id.to_string(),
            timestamp,
        })
    }

    async fn refresh_usage(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<UsageSnapshot, AgentError> {
        let app_type = Self::parse_app(app)?;
        let result = query_provider_usage_for_remote(&self.state, app_type, provider_id)
            .await
            .map_err(|error| AgentError::backend(error.to_string()))?;
        let now = Utc::now().to_rfc3339();
        let snapshot = if result.success {
            UsageSnapshot {
                state: UsageState::Available,
                items: result
                    .data
                    .unwrap_or_default()
                    .into_iter()
                    .map(|item| UsageItem {
                        plan_name: item.plan_name,
                        total: item.total,
                        used: item.used,
                        remaining: item.remaining,
                        unit: item.unit,
                        extra: item.extra,
                    })
                    .collect(),
                last_refresh: Some(now),
                error: None,
            }
        } else {
            let message = result
                .error
                .unwrap_or_else(|| "Usage query failed".to_string());
            let unsupported = message.eq_ignore_ascii_case("unsupported")
                || message.contains("not configured")
                || message.contains("requires the CC Switch desktop process");
            UsageSnapshot {
                state: if unsupported {
                    UsageState::Unsupported
                } else {
                    UsageState::Error
                },
                items: Vec::new(),
                last_refresh: Some(now),
                error: Some(message),
            }
        };
        self.usage_cache
            .write()
            .await
            .insert((app.to_string(), provider_id.to_string()), snapshot.clone());
        Ok(snapshot)
    }

    async fn refresh_all_usage(&self) -> Result<RefreshAllResponse, AgentError> {
        let mut results = Vec::new();
        for app in AppType::all() {
            let app_id = app.as_str().to_string();
            let providers = ProviderService::list(&self.state, app)
                .map_err(|error| AgentError::backend(error.to_string()))?;
            for provider in providers.values() {
                let usage = self
                    .refresh_usage(&app_id, &provider.id)
                    .await
                    .unwrap_or_else(|error| UsageSnapshot {
                        state: UsageState::Error,
                        items: Vec::new(),
                        last_refresh: Some(Utc::now().to_rfc3339()),
                        error: Some(error.message),
                    });
                results.push(ProviderRefreshResult {
                    app: app_id.clone(),
                    provider_id: provider.id.clone(),
                    usage,
                });
            }
        }
        Ok(RefreshAllResponse { results })
    }

    async fn proxy_status(&self) -> Result<ProxyStatus, AgentError> {
        let owned_status = self
            .state
            .proxy_service
            .get_status()
            .await
            .map_err(AgentError::backend)?;
        if owned_status.running {
            return Ok(remote_proxy_status(owned_status));
        }

        let config = self
            .state
            .proxy_service
            .get_config()
            .await
            .map_err(AgentError::backend)?;
        let configured_enabled = self
            .state
            .db
            .get_global_proxy_config()
            .await
            .map_err(|error| AgentError::backend(error.to_string()))?
            .proxy_enabled;
        if let Some(desktop_status) = probe_external_proxy(&self.proxy_probe_client, &config).await
        {
            return Ok(remote_proxy_status(desktop_status));
        }

        Ok(unobserved_proxy_status(&config, configured_enabled))
    }

    async fn start_proxy(&self) -> Result<ProxyStatus, AgentError> {
        let status = self.proxy_status().await?;
        ensure_proxy_status_known(&status)?;
        if status.running {
            return Ok(status);
        }
        self.state
            .proxy_service
            .start()
            .await
            .map_err(AgentError::backend)?;
        self.proxy_status().await
    }

    async fn stop_proxy(&self) -> Result<ProxyStatus, AgentError> {
        let owned_status = self
            .state
            .proxy_service
            .get_status()
            .await
            .map_err(AgentError::backend)?;
        let owned_running = owned_status.running;
        let status = if owned_running {
            remote_proxy_status(owned_status)
        } else {
            self.proxy_status().await?
        };
        ensure_proxy_status_known(&status)?;
        if !should_stop_owned_proxy(owned_running, status.running)? {
            return Ok(status);
        }

        self.state
            .proxy_service
            .stop_with_restore()
            .await
            .map_err(AgentError::backend)?;
        self.proxy_status().await
    }

    async fn failover_status(&self, app: &str) -> Result<FailoverStatus, AgentError> {
        let app_type = Self::parse_app(app)?;
        let config = self
            .state
            .db
            .get_proxy_config_for_app(app_type.as_str())
            .await
            .map_err(|error| AgentError::backend(error.to_string()))?;
        let proxy = self.proxy_status().await?;
        let queue = self.failover_queue(app).await?;
        let current = ProviderService::current(&self.state, app_type)
            .ok()
            .filter(|value| !value.is_empty());
        let mut reasons = Vec::new();
        if proxy.runtime_state == ProxyRuntimeState::Unknown {
            reasons.push("Local proxy status could not be confirmed".to_string());
        } else if !proxy.running {
            reasons.push("Local proxy is not running".to_string());
        }
        if !config.enabled {
            reasons.push("App takeover is not enabled".to_string());
        }
        if queue.is_empty() {
            reasons.push("Failover queue is empty".to_string());
        }
        Ok(FailoverStatus {
            enabled: config.auto_failover_enabled,
            proxy_enabled: proxy.running,
            takeover_enabled: config.enabled,
            current_provider: current,
            active_failover_state: if config.auto_failover_enabled {
                "armed".to_string()
            } else {
                "disabled".to_string()
            },
            prerequisite_status: FailoverPrerequisites {
                proxy_running: proxy.running,
                takeover_enabled: config.enabled,
                queue_configured: !queue.is_empty(),
                ready: reasons.is_empty(),
                reasons,
            },
            circuit_breaker: CircuitBreakerInfo {
                failure_threshold: config.circuit_failure_threshold,
                success_threshold: config.circuit_success_threshold,
                timeout_seconds: config.circuit_timeout_seconds,
                error_rate_threshold: config.circuit_error_rate_threshold,
                minimum_requests: config.circuit_min_requests,
            },
            queue,
        })
    }

    async fn set_failover(
        &self,
        app: &str,
        enabled: bool,
        with_prerequisites: bool,
    ) -> Result<FailoverStatus, AgentError> {
        let app_type = Self::parse_app(app)?;
        if enabled && with_prerequisites {
            let owned_status = self
                .state
                .proxy_service
                .get_status()
                .await
                .map_err(AgentError::backend)?;
            let owned_running = owned_status.running;
            let observed_status = if owned_running {
                remote_proxy_status(owned_status)
            } else {
                self.proxy_status().await?
            };
            ensure_proxy_status_known(&observed_status)?;

            if !observed_status.running {
                self.start_proxy().await?;
                self.state
                    .proxy_service
                    .set_takeover_for_app(app_type.as_str(), true)
                    .await
                    .map_err(AgentError::backend)?;
            } else if owned_running {
                self.state
                    .proxy_service
                    .set_takeover_for_app(app_type.as_str(), true)
                    .await
                    .map_err(AgentError::backend)?;
            } else {
                self.state
                    .proxy_service
                    .set_takeover_for_app_with_external_proxy(app_type.as_str(), true)
                    .await
                    .map_err(AgentError::backend)?;
            }
        } else if enabled {
            let status = self.failover_status(app).await?;
            if !status.prerequisite_status.ready {
                return Err(AgentError::conflict(
                    "failover_prerequisites_missing",
                    status.prerequisite_status.reasons.join("; "),
                ));
            }
        }
        set_auto_failover_for_remote(&self.state, app_type, enabled)
            .await
            .map_err(|error| AgentError::backend(error.to_string()))?;
        self.push_event(FailoverEvent {
            id: Uuid::new_v4().to_string(),
            timestamp: Utc::now().to_rfc3339(),
            app: app.to_string(),
            from_provider: None,
            to_provider: None,
            reason: if enabled {
                "Auto failover enabled"
            } else {
                "Auto failover disabled"
            }
            .to_string(),
            retries: 0,
            result: "Success".to_string(),
        })
        .await;
        self.failover_status(app).await
    }

    async fn failover_queue(&self, app: &str) -> Result<Vec<FailoverQueueItem>, AgentError> {
        let app_type = Self::parse_app(app)?;
        let queue = self
            .state
            .db
            .get_failover_queue(app_type.as_str())
            .map_err(|error| AgentError::backend(error.to_string()))?;
        let mut output = Vec::with_capacity(queue.len());
        for (index, item) in queue.into_iter().enumerate() {
            let health = self
                .health_cache
                .read()
                .await
                .get(&(app.to_string(), item.provider_id.clone()))
                .cloned()
                .unwrap_or_default();
            output.push(FailoverQueueItem {
                provider_id: item.provider_id,
                provider_name: item.provider_name,
                priority: index + 1,
                health,
            });
        }
        Ok(output)
    }

    async fn update_failover_queue(
        &self,
        app: &str,
        provider_ids: Vec<String>,
    ) -> Result<Vec<FailoverQueueItem>, AgentError> {
        let app_type = Self::parse_app(app)?;
        let config = self
            .state
            .db
            .get_proxy_config_for_app(app_type.as_str())
            .await
            .map_err(|error| AgentError::backend(error.to_string()))?;
        if config.auto_failover_enabled && provider_ids.is_empty() {
            return Err(AgentError::conflict(
                "queue_required",
                "Disable failover before clearing its queue",
            ));
        }
        update_failover_queue_for_remote(&self.state, app_type, &provider_ids)
            .map_err(|error| AgentError::backend(error.to_string()))?;
        self.failover_queue(app).await
    }

    async fn provider_health(&self) -> Result<Vec<ProviderSummary>, AgentError> {
        let mut all = Vec::new();
        for app in AppType::all() {
            all.extend(self.providers(app.as_str()).await?);
        }
        Ok(all)
    }

    async fn check_health(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<HealthSnapshot, AgentError> {
        let app_type = Self::parse_app(app)?;
        let providers = ProviderService::list(&self.state, app_type.clone())
            .map_err(|error| AgentError::backend(error.to_string()))?;
        let provider = providers
            .get(provider_id)
            .ok_or_else(|| AgentError::not_found("Provider not found"))?;
        if !provider_supports_reachability_check(provider) {
            return Err(AgentError::bad_request(
                "health_check_unsupported",
                "Official OAuth providers do not support independent health checks; use passive request health instead",
            ));
        }
        let checked_at = Utc::now().to_rfc3339();
        let snapshot = match check_provider_reachability(&self.state, app_type, provider_id).await {
            Ok(result) => HealthSnapshot {
                status: match result.status {
                    HealthStatus::Operational => HealthState::Healthy,
                    HealthStatus::Degraded => HealthState::Slow,
                    HealthStatus::Failed => HealthState::Unavailable,
                },
                latency_ms: result.response_time_ms,
                http_status: result.http_status,
                error: (!result.success).then_some(result.message),
                last_check: Some(checked_at),
                retry_count: Some(result.retry_count),
                model: (!result.model_used.is_empty()).then_some(result.model_used),
                endpoint: None,
            },
            Err(error) => HealthSnapshot {
                status: HealthState::Unknown,
                error: Some(error.to_string()),
                last_check: Some(checked_at),
                ..Default::default()
            },
        };
        self.health_cache
            .write()
            .await
            .insert((app.to_string(), provider_id.to_string()), snapshot.clone());
        Ok(snapshot)
    }

    async fn check_all_health(&self) -> Result<Vec<ProviderSummary>, AgentError> {
        for app in AppType::all() {
            let app_id = app.as_str().to_string();
            let providers = ProviderService::list(&self.state, app)
                .map_err(|error| AgentError::backend(error.to_string()))?;
            for provider in providers.values() {
                if !provider_supports_reachability_check(provider) {
                    continue;
                }
                let _ = self.check_health(&app_id, &provider.id).await;
            }
        }
        self.provider_health().await
    }

    async fn events(&self, app: &str) -> Result<Vec<FailoverEvent>, AgentError> {
        let _ = Self::parse_app(app)?;
        Ok(self
            .events
            .read()
            .await
            .iter()
            .filter(|event| event.app == app)
            .cloned()
            .collect())
    }
}

#[derive(Clone)]
pub struct MockBackend {
    state: Arc<RwLock<MockState>>,
}

struct MockState {
    current: String,
    proxy_running: bool,
    failover_enabled: bool,
    takeover_enabled: bool,
    queue: Vec<String>,
    providers: Vec<ProviderSummary>,
    events: Vec<FailoverEvent>,
}

impl MockBackend {
    pub fn new() -> Self {
        let usage = UsageSnapshot {
            state: UsageState::Available,
            items: vec![UsageItem {
                plan_name: Some("Developer".to_string()),
                total: Some(200.0),
                used: Some(73.58),
                remaining: Some(126.42),
                unit: Some("CNY".to_string()),
                extra: None,
            }],
            last_refresh: Some(Utc::now().to_rfc3339()),
            error: None,
        };
        let healthy = HealthSnapshot {
            status: HealthState::Healthy,
            latency_ms: Some(382),
            http_status: Some(200),
            last_check: Some(Utc::now().to_rfc3339()),
            retry_count: Some(0),
            error: None,
            model: None,
            endpoint: None,
        };
        // Public-facing simulator screenshots use deliberately generic demo names.
        // Keep the mock backend free of any real CC Switch provider identity.
        let providers = [
            ("demo-a", "演示线路 A"),
            ("demo-b", "演示线路 B"),
            ("demo-c", "演示线路 C"),
        ]
        .iter()
        .enumerate()
        .map(|(index, (id, name))| ProviderSummary {
            id: (*id).to_string(),
            name: name.to_string(),
            provider_type: "custom".to_string(),
            supports_health_check: true,
            enabled: true,
            active: index == 0,
            notes: None,
            usage: usage.clone(),
            health: healthy.clone(),
        })
        .collect();
        Self {
            state: Arc::new(RwLock::new(MockState {
                current: "demo-a".to_string(),
                proxy_running: false,
                failover_enabled: false,
                takeover_enabled: false,
                queue: vec!["demo-a".to_string(), "demo-b".to_string()],
                providers,
                events: Vec::new(),
            })),
        }
    }

    async fn failover(&self) -> FailoverStatus {
        let state = self.state.read().await;
        let queue = state
            .queue
            .iter()
            .enumerate()
            .filter_map(|(index, id)| {
                state
                    .providers
                    .iter()
                    .find(|provider| &provider.id == id)
                    .map(|provider| FailoverQueueItem {
                        provider_id: provider.id.clone(),
                        provider_name: provider.name.clone(),
                        priority: index + 1,
                        health: provider.health.clone(),
                    })
            })
            .collect::<Vec<_>>();
        let reasons = [
            (!state.proxy_running).then_some("Local proxy is not running".to_string()),
            (!state.takeover_enabled).then_some("App takeover is not enabled".to_string()),
            state
                .queue
                .is_empty()
                .then_some("Failover queue is empty".to_string()),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>();
        FailoverStatus {
            enabled: state.failover_enabled,
            proxy_enabled: state.proxy_running,
            takeover_enabled: state.takeover_enabled,
            queue,
            current_provider: Some(state.current.clone()),
            active_failover_state: if state.failover_enabled {
                "armed"
            } else {
                "disabled"
            }
            .to_string(),
            prerequisite_status: FailoverPrerequisites {
                proxy_running: state.proxy_running,
                takeover_enabled: state.takeover_enabled,
                queue_configured: !state.queue.is_empty(),
                ready: reasons.is_empty(),
                reasons,
            },
            circuit_breaker: CircuitBreakerInfo {
                failure_threshold: 4,
                success_threshold: 2,
                timeout_seconds: 60,
                error_rate_threshold: 0.6,
                minimum_requests: 10,
            },
        }
    }
}

impl Default for MockBackend {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl RemoteBackend for MockBackend {
    async fn system_status(&self) -> Result<SystemStatus, AgentError> {
        let proxy = self.proxy_status().await?;
        Ok(SystemStatus {
            cc_switch_version: CC_SWITCH_VERSION.to_string(),
            agent_version: env!("CARGO_PKG_VERSION").to_string(),
            host_name: "演示 Mac".to_string(),
            uptime_seconds: 42,
            proxy,
            takeover_active: self.state.read().await.takeover_enabled,
            connected_devices: 0,
            connected_apps: vec![ConnectedApp {
                id: "codex".to_string(),
                name: "Codex".to_string(),
                current_provider_id: Some(self.state.read().await.current.clone()),
            }],
        })
    }

    async fn apps(&self) -> Result<Vec<AppSummary>, AgentError> {
        Ok(vec![AppSummary {
            id: "codex".to_string(),
            name: "Codex".to_string(),
            supports_switching: true,
            supports_proxy: true,
            supports_failover: true,
        }])
    }

    async fn providers(&self, app: &str) -> Result<Vec<ProviderSummary>, AgentError> {
        ensure_mock_app(app)?;
        Ok(self.state.read().await.providers.clone())
    }

    async fn current_provider(&self, app: &str) -> Result<String, AgentError> {
        ensure_mock_app(app)?;
        Ok(self.state.read().await.current.clone())
    }

    async fn switch_provider(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<SwitchResponse, AgentError> {
        ensure_mock_app(app)?;
        let mut state = self.state.write().await;
        if !state
            .providers
            .iter()
            .any(|provider| provider.id == provider_id)
        {
            return Err(AgentError::not_found("Provider not found"));
        }
        let previous = state.current.clone();
        state.current = provider_id.to_string();
        for provider in &mut state.providers {
            provider.active = provider.id == provider_id;
        }
        Ok(SwitchResponse {
            success: true,
            previous_provider: Some(previous),
            current_provider: provider_id.to_string(),
            timestamp: Utc::now().to_rfc3339(),
        })
    }

    async fn refresh_usage(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<UsageSnapshot, AgentError> {
        ensure_mock_app(app)?;
        let mut state = self.state.write().await;
        let provider = state
            .providers
            .iter_mut()
            .find(|provider| provider.id == provider_id)
            .ok_or_else(|| AgentError::not_found("Provider not found"))?;
        provider.usage.last_refresh = Some(Utc::now().to_rfc3339());
        Ok(provider.usage.clone())
    }

    async fn refresh_all_usage(&self) -> Result<RefreshAllResponse, AgentError> {
        let providers = self.state.read().await.providers.clone();
        Ok(RefreshAllResponse {
            results: providers
                .into_iter()
                .map(|provider| ProviderRefreshResult {
                    app: "codex".to_string(),
                    provider_id: provider.id,
                    usage: provider.usage,
                })
                .collect(),
        })
    }

    async fn proxy_status(&self) -> Result<ProxyStatus, AgentError> {
        let running = self.state.read().await.proxy_running;
        Ok(ProxyStatus {
            running,
            runtime_state: if running {
                ProxyRuntimeState::Running
            } else {
                ProxyRuntimeState::Stopped
            },
            address: "127.0.0.1".to_string(),
            port: 15721,
            ..Default::default()
        })
    }

    async fn start_proxy(&self) -> Result<ProxyStatus, AgentError> {
        self.state.write().await.proxy_running = true;
        self.proxy_status().await
    }

    async fn stop_proxy(&self) -> Result<ProxyStatus, AgentError> {
        let mut state = self.state.write().await;
        state.proxy_running = false;
        state.takeover_enabled = false;
        state.failover_enabled = false;
        drop(state);
        self.proxy_status().await
    }

    async fn failover_status(&self, app: &str) -> Result<FailoverStatus, AgentError> {
        ensure_mock_app(app)?;
        Ok(self.failover().await)
    }

    async fn set_failover(
        &self,
        app: &str,
        enabled: bool,
        with_prerequisites: bool,
    ) -> Result<FailoverStatus, AgentError> {
        ensure_mock_app(app)?;
        let mut state = self.state.write().await;
        if enabled && with_prerequisites {
            state.proxy_running = true;
            state.takeover_enabled = true;
        }
        if enabled && (!state.proxy_running || !state.takeover_enabled || state.queue.is_empty()) {
            return Err(AgentError::conflict(
                "failover_prerequisites_missing",
                "Failover prerequisites are missing",
            ));
        }
        state.failover_enabled = enabled;
        drop(state);
        Ok(self.failover().await)
    }

    async fn failover_queue(&self, app: &str) -> Result<Vec<FailoverQueueItem>, AgentError> {
        ensure_mock_app(app)?;
        Ok(self.failover().await.queue)
    }

    async fn update_failover_queue(
        &self,
        app: &str,
        provider_ids: Vec<String>,
    ) -> Result<Vec<FailoverQueueItem>, AgentError> {
        ensure_mock_app(app)?;
        let mut state = self.state.write().await;
        if provider_ids
            .iter()
            .any(|id| !state.providers.iter().any(|provider| &provider.id == id))
        {
            return Err(AgentError::bad_request(
                "invalid_queue",
                "Queue contains an unknown provider",
            ));
        }
        state.queue = provider_ids;
        drop(state);
        Ok(self.failover().await.queue)
    }

    async fn provider_health(&self) -> Result<Vec<ProviderSummary>, AgentError> {
        self.providers("codex").await
    }

    async fn check_health(
        &self,
        app: &str,
        provider_id: &str,
    ) -> Result<HealthSnapshot, AgentError> {
        ensure_mock_app(app)?;
        self.state
            .read()
            .await
            .providers
            .iter()
            .find(|provider| provider.id == provider_id)
            .map(|provider| provider.health.clone())
            .ok_or_else(|| AgentError::not_found("Provider not found"))
    }

    async fn check_all_health(&self) -> Result<Vec<ProviderSummary>, AgentError> {
        self.provider_health().await
    }

    async fn events(&self, app: &str) -> Result<Vec<FailoverEvent>, AgentError> {
        ensure_mock_app(app)?;
        Ok(self.state.read().await.events.clone())
    }
}

fn ensure_mock_app(app: &str) -> Result<(), AgentError> {
    if app == "codex" {
        Ok(())
    } else {
        Err(AgentError::bad_request(
            "unsupported_app",
            "Mock mode exposes Codex only",
        ))
    }
}

fn display_app_name(app: &AppType) -> &'static str {
    match app {
        AppType::Claude => "Claude Code",
        AppType::ClaudeDesktop => "Claude Desktop",
        AppType::Codex => "Codex",
        AppType::Gemini => "Gemini",
        AppType::GrokBuild => "Grok Build",
        AppType::OpenCode => "OpenCode",
        AppType::OpenClaw => "OpenClaw",
        AppType::Hermes => "Hermes",
    }
}

pub fn host_name() -> String {
    hostname::get()
        .ok()
        .and_then(|value| value.into_string().ok())
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| "Mac".to_string())
}

fn remote_proxy_status(status: CcProxyStatus) -> ProxyStatus {
    ProxyStatus {
        running: status.running,
        runtime_state: if status.running {
            ProxyRuntimeState::Running
        } else {
            ProxyRuntimeState::Stopped
        },
        address: status.address,
        port: status.port,
        active_connections: status.active_connections,
        total_requests: status.total_requests,
        success_requests: status.success_requests,
        failed_requests: status.failed_requests,
        uptime_seconds: status.uptime_seconds,
        current_provider: status.current_provider,
        last_error: status.last_error,
        failover_count: status.failover_count,
    }
}

fn passive_health_snapshot(passive: CcProviderHealth) -> HealthSnapshot {
    let has_observation = passive.last_success_at.is_some()
        || passive.last_failure_at.is_some()
        || passive.consecutive_failures > 0
        || passive.last_error.is_some();
    if !has_observation {
        return HealthSnapshot::default();
    }

    HealthSnapshot {
        status: if !passive.is_healthy {
            HealthState::Unavailable
        } else if passive.consecutive_failures > 0 {
            HealthState::Slow
        } else {
            HealthState::Healthy
        },
        error: passive.last_error,
        last_check: Some(passive.updated_at),
        retry_count: Some(passive.consecutive_failures),
        ..Default::default()
    }
}

fn load_persisted_events(database: &Database) -> VecDeque<FailoverEvent> {
    let Some(json) = database
        .get_setting(REMOTE_EVENTS_SETTING_KEY)
        .ok()
        .flatten()
    else {
        return VecDeque::new();
    };
    match serde_json::from_str::<Vec<FailoverEvent>>(&json) {
        Ok(mut events) => {
            events.truncate(100);
            events.into()
        }
        Err(error) => {
            tracing::warn!(%error, "ignored invalid persisted remote activity");
            VecDeque::new()
        }
    }
}

async fn probe_external_proxy(
    client: &reqwest::Client,
    config: &CcProxyConfig,
) -> Option<CcProxyStatus> {
    let url = proxy_status_url(config)?;
    for attempt in 0..PROXY_PROBE_ATTEMPTS {
        if let Some(status) = probe_external_proxy_once(client, url.clone(), config).await {
            return Some(status);
        }
        if attempt + 1 < PROXY_PROBE_ATTEMPTS {
            tokio::time::sleep(PROXY_PROBE_RETRY_DELAY).await;
        }
    }
    None
}

async fn probe_external_proxy_once(
    client: &reqwest::Client,
    url: Url,
    config: &CcProxyConfig,
) -> Option<CcProxyStatus> {
    let response = client.get(url).send().await.ok()?;
    if !response.status().is_success() {
        return None;
    }
    let status = response.json::<CcProxyStatus>().await.ok()?;
    proxy_status_matches_config(&status, config).then_some(status)
}

fn unobserved_proxy_status(config: &CcProxyConfig, configured_enabled: bool) -> ProxyStatus {
    let runtime_state = if configured_enabled {
        ProxyRuntimeState::Unknown
    } else {
        ProxyRuntimeState::Stopped
    };
    ProxyStatus {
        running: false,
        runtime_state,
        address: config.listen_address.clone(),
        port: config.listen_port,
        last_error: (runtime_state == ProxyRuntimeState::Unknown).then(|| {
            "CC Switch proxy is enabled, but its live status could not be confirmed".to_string()
        }),
        ..Default::default()
    }
}

fn ensure_proxy_status_known(status: &ProxyStatus) -> Result<(), AgentError> {
    if status.runtime_state == ProxyRuntimeState::Unknown {
        return Err(AgentError::unavailable(
            "proxy_status_unknown",
            "CC Switch proxy is enabled, but its live status could not be confirmed; refresh and retry",
        ));
    }
    Ok(())
}

fn proxy_status_url(config: &CcProxyConfig) -> Option<Url> {
    if config.listen_port == 0 {
        return None;
    }
    let bind_address = config.listen_address.trim();
    let connect_address = match bind_address {
        "" | "0.0.0.0" => "127.0.0.1",
        "::" | "[::]" => "::1",
        value => value
            .strip_prefix('[')
            .and_then(|value| value.strip_suffix(']'))
            .unwrap_or(value),
    };
    let address = SocketAddr::new(connect_address.parse::<IpAddr>().ok()?, config.listen_port);
    Url::parse(&format!("http://{address}/status")).ok()
}

fn proxy_status_matches_config(status: &CcProxyStatus, config: &CcProxyConfig) -> bool {
    status.running
        && status.port == config.listen_port
        && status.address.trim() == config.listen_address.trim()
}

fn should_stop_owned_proxy(
    owned_running: bool,
    observed_running: bool,
) -> Result<bool, AgentError> {
    match (owned_running, observed_running) {
        (true, _) => Ok(true),
        (false, false) => Ok(false),
        (false, true) => Err(AgentError::conflict(
            "proxy_managed_by_cc_switch_desktop",
            "The proxy is running in the CC Switch desktop process and cannot be stopped by Remote Agent",
        )),
    }
}

#[cfg(test)]
mod proxy_probe_tests {
    use super::*;
    use axum::{http::StatusCode, response::IntoResponse, routing::get, Json, Router};
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn proxy_config(address: &str, port: u16) -> CcProxyConfig {
        CcProxyConfig {
            listen_address: address.to_string(),
            listen_port: port,
            ..Default::default()
        }
    }

    fn passive_health(
        is_healthy: bool,
        consecutive_failures: u32,
        last_success_at: Option<&str>,
        last_failure_at: Option<&str>,
    ) -> CcProviderHealth {
        CcProviderHealth {
            provider_id: "provider".to_string(),
            app_type: "codex".to_string(),
            is_healthy,
            consecutive_failures,
            last_success_at: last_success_at.map(str::to_string),
            last_failure_at: last_failure_at.map(str::to_string),
            last_error: None,
            updated_at: "2026-08-11T12:00:00Z".to_string(),
        }
    }

    fn activity_event(id: &str) -> FailoverEvent {
        FailoverEvent {
            id: id.to_string(),
            timestamp: "2026-08-11T12:00:00Z".to_string(),
            app: "codex".to_string(),
            from_provider: Some("first".to_string()),
            to_provider: Some("second".to_string()),
            reason: "Remote provider switch".to_string(),
            retries: 0,
            result: "Success".to_string(),
        }
    }

    fn running_status(address: &str, port: u16) -> CcProxyStatus {
        CcProxyStatus {
            running: true,
            address: address.to_string(),
            port,
            total_requests: 42,
            success_requests: 40,
            failed_requests: 2,
            current_provider: Some("Provider A".to_string()),
            failover_count: 3,
            ..Default::default()
        }
    }

    fn test_client() -> reqwest::Client {
        reqwest::Client::builder()
            .timeout(PROXY_PROBE_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .build()
            .expect("test client")
    }

    async fn backend_with_official_provider() -> RealBackend {
        let database = Database::memory().expect("test database");
        let mut provider = cc_switch_lib::Provider::with_id(
            "codex-official".to_string(),
            "OpenAI Official".to_string(),
            serde_json::json!({ "auth": {}, "config": "" }),
            None,
        );
        provider.category = Some("official".to_string());
        database
            .save_provider("codex", &provider)
            .expect("save official provider");
        database
            .update_provider_health_with_threshold(
                "codex-official",
                "codex",
                false,
                Some("previous real request failed".to_string()),
                1,
            )
            .await
            .expect("save passive health");

        RealBackend {
            state: Arc::new(AppState::new(Arc::new(database))),
            started: Instant::now(),
            proxy_probe_client: test_client(),
            usage_cache: RwLock::new(HashMap::new()),
            health_cache: RwLock::new(HashMap::new()),
            events: RwLock::new(VecDeque::new()),
        }
    }

    #[test]
    fn proxy_status_url_uses_loopback_for_unspecified_bind_addresses() {
        let ipv4 = proxy_status_url(&proxy_config("0.0.0.0", 15721)).expect("IPv4 URL");
        let ipv6 = proxy_status_url(&proxy_config("::", 15721)).expect("IPv6 URL");

        assert_eq!(ipv4.as_str(), "http://127.0.0.1:15721/status");
        assert_eq!(ipv6.as_str(), "http://[::1]:15721/status");
        assert!(proxy_status_url(&proxy_config("127.0.0.1", 0)).is_none());
    }

    #[test]
    fn passive_health_without_observations_remains_unknown() {
        let snapshot = passive_health_snapshot(passive_health(true, 0, None, None));

        assert_eq!(snapshot.status, HealthState::Unknown);
        assert!(snapshot.last_check.is_none());
    }

    #[test]
    fn passive_health_uses_real_observation_and_failure_state() {
        let healthy =
            passive_health_snapshot(passive_health(true, 0, Some("2026-08-11T11:59:00Z"), None));
        let degraded =
            passive_health_snapshot(passive_health(true, 2, None, Some("2026-08-11T11:59:00Z")));
        let unavailable =
            passive_health_snapshot(passive_health(false, 5, None, Some("2026-08-11T11:59:00Z")));

        assert_eq!(healthy.status, HealthState::Healthy);
        assert_eq!(degraded.status, HealthState::Slow);
        assert_eq!(degraded.retry_count, Some(2));
        assert_eq!(unavailable.status, HealthState::Unavailable);
        assert_eq!(
            unavailable.last_check.as_deref(),
            Some("2026-08-11T12:00:00Z")
        );
    }

    #[tokio::test]
    async fn official_health_check_is_structured_unsupported_without_cache_pollution() {
        let backend = backend_with_official_provider().await;

        let error = backend
            .check_health("codex", "codex-official")
            .await
            .expect_err("official health check must be unsupported");

        assert_eq!(error.status, StatusCode::BAD_REQUEST);
        assert_eq!(error.code, "health_check_unsupported");
        assert!(!error.retryable);
        assert!(backend.health_cache.read().await.is_empty());

        let providers = backend.providers("codex").await.expect("providers");
        let official = providers
            .iter()
            .find(|provider| provider.id == "codex-official")
            .expect("official provider");
        assert!(!official.supports_health_check);
        assert_eq!(official.health.status, HealthState::Unavailable);
        assert_eq!(
            official.health.error.as_deref(),
            Some("previous real request failed")
        );
    }

    #[tokio::test]
    async fn batch_health_check_skips_official_and_preserves_passive_health() {
        let backend = backend_with_official_provider().await;

        let providers = backend.check_all_health().await.expect("batch health");

        assert!(backend.health_cache.read().await.is_empty());
        let official = providers
            .iter()
            .find(|provider| provider.id == "codex-official")
            .expect("official provider");
        assert!(!official.supports_health_check);
        assert_eq!(official.health.status, HealthState::Unavailable);
        assert_eq!(
            official.health.error.as_deref(),
            Some("previous real request failed")
        );
    }

    #[test]
    fn persisted_remote_activity_survives_backend_restart() {
        let database = Database::memory().expect("test database");
        let encoded = serde_json::to_string(&vec![activity_event("new"), activity_event("old")])
            .expect("encode events");
        database
            .set_setting(REMOTE_EVENTS_SETTING_KEY, &encoded)
            .expect("persist events");

        let loaded = load_persisted_events(&database);

        assert_eq!(loaded.len(), 2);
        assert_eq!(loaded.front().map(|event| event.id.as_str()), Some("new"));
    }

    #[test]
    fn only_an_agent_owned_proxy_can_be_stopped() {
        assert!(should_stop_owned_proxy(true, true).expect("Agent-owned proxy"));
        assert!(!should_stop_owned_proxy(false, false).expect("stopped proxy"));

        let error = should_stop_owned_proxy(false, true).expect_err("desktop-owned proxy");
        assert_eq!(error.code, "proxy_managed_by_cc_switch_desktop");
        assert_eq!(error.status, axum::http::StatusCode::CONFLICT);
    }

    #[test]
    fn enabled_but_unobserved_proxy_is_unknown() {
        let status = unobserved_proxy_status(&proxy_config("127.0.0.1", 15721), true);

        assert!(!status.running);
        assert_eq!(status.runtime_state, ProxyRuntimeState::Unknown);
        assert!(status.last_error.is_some());
    }

    #[test]
    fn disabled_and_unobserved_proxy_is_stopped() {
        let status = unobserved_proxy_status(&proxy_config("127.0.0.1", 15721), false);

        assert!(!status.running);
        assert_eq!(status.runtime_state, ProxyRuntimeState::Stopped);
        assert!(status.last_error.is_none());
    }

    #[test]
    fn unknown_proxy_state_blocks_start_and_stop_actions() {
        let status = unobserved_proxy_status(&proxy_config("127.0.0.1", 15721), true);

        for action in ["start", "stop"] {
            let error = ensure_proxy_status_known(&status).expect_err("unknown state must fail");
            assert_eq!(
                error.code, "proxy_status_unknown",
                "{action} must be blocked"
            );
            assert_eq!(error.status, StatusCode::SERVICE_UNAVAILABLE);
            assert!(error.retryable);
        }
    }

    #[tokio::test]
    async fn external_probe_reads_running_cc_switch_status() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind test server");
        let port = listener.local_addr().expect("local address").port();
        let expected = running_status("127.0.0.1", port);
        let response = expected.clone();
        let app = Router::new().route(
            "/status",
            get(move || {
                let response = response.clone();
                async move { Json(response) }
            }),
        );
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.expect("serve test status");
        });

        let actual = probe_external_proxy(&test_client(), &proxy_config("127.0.0.1", port))
            .await
            .expect("running status");
        server.abort();

        assert!(actual.running);
        assert_eq!(actual.total_requests, 42);
        assert_eq!(actual.current_provider.as_deref(), Some("Provider A"));
        assert_eq!(actual.failover_count, 3);
    }

    #[tokio::test]
    async fn external_probe_retries_after_a_transient_status_failure() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind test server");
        let port = listener.local_addr().expect("local address").port();
        let response = running_status("127.0.0.1", port);
        let attempts = Arc::new(AtomicUsize::new(0));
        let handler_attempts = Arc::clone(&attempts);
        let app = Router::new().route(
            "/status",
            get(move || {
                let response = response.clone();
                let handler_attempts = Arc::clone(&handler_attempts);
                async move {
                    if handler_attempts.fetch_add(1, Ordering::SeqCst) == 0 {
                        StatusCode::SERVICE_UNAVAILABLE.into_response()
                    } else {
                        Json(response).into_response()
                    }
                }
            }),
        );
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.expect("serve test status");
        });

        let actual = probe_external_proxy(&test_client(), &proxy_config("127.0.0.1", port))
            .await
            .expect("second probe should succeed");
        server.abort();

        assert!(actual.running);
        assert_eq!(attempts.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn external_probe_rejects_status_from_a_different_proxy_port() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind test server");
        let port = listener.local_addr().expect("local address").port();
        let response = running_status("127.0.0.1", port.saturating_add(1));
        let app = Router::new().route("/status", get(move || async move { Json(response) }));
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.expect("serve test status");
        });

        let actual = probe_external_proxy(&test_client(), &proxy_config("127.0.0.1", port)).await;
        server.abort();

        assert!(actual.is_none());
    }
}
