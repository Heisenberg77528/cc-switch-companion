use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemStatus {
    pub cc_switch_version: String,
    pub agent_version: String,
    pub host_name: String,
    pub uptime_seconds: u64,
    pub proxy: ProxyStatus,
    pub takeover_active: bool,
    pub connected_devices: usize,
    pub connected_apps: Vec<ConnectedApp>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConnectedApp {
    pub id: String,
    pub name: String,
    pub current_provider_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppSummary {
    pub id: String,
    pub name: String,
    pub supports_switching: bool,
    pub supports_proxy: bool,
    pub supports_failover: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderSummary {
    pub id: String,
    pub name: String,
    pub provider_type: String,
    pub supports_health_check: bool,
    pub enabled: bool,
    pub active: bool,
    pub notes: Option<String>,
    pub usage: UsageSnapshot,
    pub health: HealthSnapshot,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum UsageState {
    Never,
    Available,
    Unsupported,
    Error,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageSnapshot {
    pub state: UsageState,
    pub items: Vec<UsageItem>,
    pub last_refresh: Option<String>,
    pub error: Option<String>,
}

impl Default for UsageSnapshot {
    fn default() -> Self {
        Self {
            state: UsageState::Never,
            items: Vec::new(),
            last_refresh: None,
            error: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageItem {
    pub plan_name: Option<String>,
    pub total: Option<f64>,
    pub used: Option<f64>,
    pub remaining: Option<f64>,
    pub unit: Option<String>,
    pub extra: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum HealthState {
    Healthy,
    Slow,
    Unavailable,
    Unknown,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HealthSnapshot {
    pub status: HealthState,
    pub latency_ms: Option<u64>,
    pub http_status: Option<u16>,
    pub error: Option<String>,
    pub last_check: Option<String>,
    pub retry_count: Option<u32>,
    pub model: Option<String>,
    pub endpoint: Option<String>,
}

impl Default for HealthSnapshot {
    fn default() -> Self {
        Self {
            status: HealthState::Unknown,
            latency_ms: None,
            http_status: None,
            error: None,
            last_check: None,
            retry_count: None,
            model: None,
            endpoint: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SwitchResponse {
    pub success: bool,
    pub previous_provider: Option<String>,
    pub current_provider: String,
    pub timestamp: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RefreshAllResponse {
    pub results: Vec<ProviderRefreshResult>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderRefreshResult {
    pub app: String,
    pub provider_id: String,
    pub usage: UsageSnapshot,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum ProxyRuntimeState {
    Running,
    #[default]
    Stopped,
    Unknown,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ProxyStatus {
    pub running: bool,
    #[serde(default)]
    pub runtime_state: ProxyRuntimeState,
    pub address: String,
    pub port: u16,
    pub active_connections: usize,
    pub total_requests: u64,
    pub success_requests: u64,
    pub failed_requests: u64,
    pub uptime_seconds: u64,
    pub current_provider: Option<String>,
    pub last_error: Option<String>,
    pub failover_count: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FailoverStatus {
    pub enabled: bool,
    pub proxy_enabled: bool,
    pub takeover_enabled: bool,
    pub queue: Vec<FailoverQueueItem>,
    pub current_provider: Option<String>,
    pub active_failover_state: String,
    pub prerequisite_status: FailoverPrerequisites,
    pub circuit_breaker: CircuitBreakerInfo,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FailoverPrerequisites {
    pub proxy_running: bool,
    pub takeover_enabled: bool,
    pub queue_configured: bool,
    pub ready: bool,
    pub reasons: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CircuitBreakerInfo {
    pub failure_threshold: u32,
    pub success_threshold: u32,
    pub timeout_seconds: u32,
    pub error_rate_threshold: f64,
    pub minimum_requests: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FailoverQueueItem {
    pub provider_id: String,
    pub provider_name: String,
    pub priority: usize,
    pub health: HealthSnapshot,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FailoverEnableRequest {
    #[serde(default)]
    pub enable_with_prerequisites: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QueueUpdateRequest {
    pub provider_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FailoverEvent {
    pub id: String,
    pub timestamp: String,
    pub app: String,
    pub from_provider: Option<String>,
    pub to_provider: Option<String>,
    pub reason: String,
    pub retries: u32,
    pub result: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairRequest {
    pub code: String,
    pub device_name: String,
    #[serde(default)]
    pub attempt_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairResponse {
    pub device_id: String,
    pub token: String,
    pub host_name: String,
    #[serde(rename = "baseURL")]
    pub base_url: String,
    pub paired_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairingStatus {
    pub pairing_enabled: bool,
    pub expires_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo {
    pub id: String,
    pub name: String,
    pub paired_at: String,
    pub last_seen: Option<String>,
    pub is_current: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RevokeDevicesResponse {
    pub revoked_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiErrorEnvelope {
    pub error: ApiErrorBody,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiErrorBody {
    pub code: String,
    pub message: String,
    pub detail: Option<String>,
    pub retryable: bool,
}
