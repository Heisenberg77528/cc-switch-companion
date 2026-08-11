use crate::error::AgentError;
use crate::models::{DeviceInfo, PairResponse};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use chrono::{Duration, Utc};
use rand::{rngs::OsRng, Rng, RngCore};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use tokio::sync::RwLock;
use uuid::Uuid;

const PAIRING_FAILURE_LIMIT: usize = 5;
const PAIRING_FAILURE_WINDOW_SECONDS: i64 = 60;

#[derive(Debug, Clone)]
struct PairingCode {
    code: String,
    expires_at: chrono::DateTime<Utc>,
}

#[derive(Debug, Clone)]
struct CachedPairingAttempt {
    code_hash: String,
    device_name: String,
    response: PairResponse,
    expires_at: chrono::DateTime<Utc>,
}

#[derive(Debug, Default)]
struct PairingFailureLimiter {
    failures: VecDeque<chrono::DateTime<Utc>>,
}

impl PairingFailureLimiter {
    fn is_limited(&mut self, now: chrono::DateTime<Utc>) -> bool {
        let cutoff = now - Duration::seconds(PAIRING_FAILURE_WINDOW_SECONDS);
        while self
            .failures
            .front()
            .is_some_and(|failure| *failure <= cutoff)
        {
            self.failures.pop_front();
        }
        self.failures.len() >= PAIRING_FAILURE_LIMIT
    }

    fn record_failure(&mut self, now: chrono::DateTime<Utc>) -> bool {
        if self.is_limited(now) {
            return true;
        }
        self.failures.push_back(now);
        self.failures.len() >= PAIRING_FAILURE_LIMIT
    }

    fn clear(&mut self) {
        self.failures.clear();
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredPairingCode {
    code_hash: String,
    expires_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredDevice {
    id: String,
    name: String,
    token_hash: String,
    paired_at: String,
    last_seen: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedState {
    devices: Vec<StoredDevice>,
    #[serde(default)]
    pairing_codes: Vec<StoredPairingCode>,
}

pub struct AuthStore {
    path: PathBuf,
    state: RwLock<PersistedState>,
    pairing: RwLock<PairingCode>,
    pairing_attempts: RwLock<HashMap<String, CachedPairingAttempt>>,
    pairing_failures: RwLock<PairingFailureLimiter>,
}

impl AuthStore {
    pub fn load(path: PathBuf) -> Result<Self, AgentError> {
        let mut state: PersistedState = if path.exists() {
            let data = std::fs::read(&path).map_err(|error| {
                AgentError::internal(format!("Failed to read agent security state: {error}"))
            })?;
            serde_json::from_slice(&data).map_err(|error| {
                AgentError::internal(format!("Failed to parse agent security state: {error}"))
            })?
        } else {
            PersistedState::default()
        };
        let pairing = Self::new_pairing_code();
        retain_unexpired_pairing_codes(&mut state.pairing_codes);
        state.pairing_codes.push(stored_pairing_code(&pairing));
        if state.pairing_codes.len() > 2 {
            state
                .pairing_codes
                .drain(..state.pairing_codes.len().saturating_sub(2));
        }
        persist_state(&path, &state)?;
        Ok(Self {
            path,
            state: RwLock::new(state),
            pairing: RwLock::new(pairing),
            pairing_attempts: RwLock::new(HashMap::new()),
            pairing_failures: RwLock::new(PairingFailureLimiter::default()),
        })
    }

    fn new_pairing_code() -> PairingCode {
        let code = format!("{:08}", OsRng.gen_range(0..100_000_000u32));
        PairingCode {
            code,
            expires_at: Utc::now() + Duration::minutes(10),
        }
    }

    pub async fn rotate_pairing_code(&self) -> Result<(String, String), AgentError> {
        let next = Self::new_pairing_code();
        let result = (next.code.clone(), next.expires_at.to_rfc3339());
        let mut pairing = self.pairing.write().await;
        let mut state = self.state.write().await;
        let mut next_state = state.clone();
        next_state.pairing_codes.clear();
        next_state.pairing_codes.push(stored_pairing_code(&next));
        self.persist(&next_state)?;
        *state = next_state;
        *pairing = next;
        self.pairing_failures.write().await.clear();
        Ok(result)
    }

    pub async fn pairing_status(&self) -> (bool, String) {
        let pairing = self.pairing.read().await;
        (
            pairing.expires_at > Utc::now(),
            pairing.expires_at.to_rfc3339(),
        )
    }

    pub async fn pairing_code(&self) -> (String, String) {
        let pairing = self.pairing.read().await;
        (pairing.code.clone(), pairing.expires_at.to_rfc3339())
    }

    pub async fn pair(
        &self,
        code: &str,
        device_name: &str,
        attempt_id: Option<&str>,
        host_name: String,
        base_url: String,
    ) -> Result<PairResponse, AgentError> {
        let name = device_name.trim();
        if name.is_empty() || name.chars().count() > 80 {
            return Err(AgentError::bad_request(
                "invalid_device_name",
                "Device name must be between 1 and 80 characters",
            ));
        }
        let attempt_id = attempt_id.map(str::trim).filter(|value| !value.is_empty());
        if let Some(value) = attempt_id {
            let valid = value.len() <= 128
                && value
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'));
            if !valid {
                return Err(AgentError::bad_request(
                    "invalid_pairing_attempt",
                    "Pairing attempt ID must contain 1 to 128 URL-safe ASCII characters",
                ));
            }
        }

        let candidate_hash = hash_token(code.trim());
        let mut pairing = self.pairing.write().await;
        let mut state = self.state.write().await;
        let mut attempts = self.pairing_attempts.write().await;
        let now = Utc::now();
        attempts.retain(|_, cached| cached.expires_at > now);
        if let Some(value) = attempt_id {
            if let Some(cached) = attempts.get(value).cloned() {
                if cached.code_hash != candidate_hash || cached.device_name != name {
                    return Err(AgentError::conflict(
                        "pairing_attempt_mismatch",
                        "Pairing attempt ID was already used with different details",
                    ));
                }
                let cached_token_hash = hash_token(&cached.response.token);
                let authorization_is_valid = state.devices.iter().any(|device| {
                    device.id == cached.response.device_id
                        && constant_time_eq(
                            device.token_hash.as_bytes(),
                            cached_token_hash.as_bytes(),
                        )
                });
                if !authorization_is_valid {
                    attempts.remove(value);
                    return Err(AgentError::unauthorized(
                        "Cached pairing authorization was revoked; generate a new pairing code",
                    ));
                }
                self.pairing_failures.write().await.clear();
                return Ok(cached.response);
            }
        }

        let mut failures = self.pairing_failures.write().await;
        if failures.is_limited(now) {
            return Err(pairing_rate_limited());
        }

        let mut next_state = state.clone();
        retain_unexpired_pairing_codes(&mut next_state.pairing_codes);
        if next_state.pairing_codes.is_empty() {
            return Err(if failures.record_failure(now) {
                pairing_rate_limited()
            } else {
                AgentError::unauthorized("Pairing code expired")
            });
        }
        if !next_state
            .pairing_codes
            .iter()
            .any(|stored| constant_time_eq(stored.code_hash.as_bytes(), candidate_hash.as_bytes()))
        {
            return Err(if failures.record_failure(now) {
                pairing_rate_limited()
            } else {
                AgentError::unauthorized("Invalid pairing code")
            });
        }

        let mut bytes = [0u8; 32];
        OsRng.fill_bytes(&mut bytes);
        let token = URL_SAFE_NO_PAD.encode(bytes);
        let paired_at = Utc::now().to_rfc3339();
        let device_id = Uuid::new_v4().to_string();
        let stored = StoredDevice {
            id: device_id.clone(),
            name: name.to_string(),
            token_hash: hash_token(&token),
            paired_at: paired_at.clone(),
            last_seen: None,
        };
        next_state.devices.push(stored);
        next_state.pairing_codes.clear();
        self.persist(&next_state)?;
        *state = next_state;
        pairing.code.clear();
        pairing.expires_at = now;
        failures.clear();

        let response = PairResponse {
            device_id,
            token,
            host_name,
            base_url,
            paired_at,
        };
        if let Some(value) = attempt_id {
            attempts.insert(
                value.to_string(),
                CachedPairingAttempt {
                    code_hash: candidate_hash,
                    device_name: name.to_string(),
                    response: response.clone(),
                    expires_at: now + Duration::minutes(10),
                },
            );
        }
        Ok(response)
    }

    pub async fn authenticate(&self, token: &str) -> Result<String, AgentError> {
        if token.is_empty() {
            return Err(AgentError::unauthorized("Missing bearer token"));
        }
        let candidate = hash_token(token);
        let mut state = self.state.write().await;
        let mut next_state = state.clone();
        let Some(device) = next_state
            .devices
            .iter_mut()
            .find(|device| constant_time_eq(device.token_hash.as_bytes(), candidate.as_bytes()))
        else {
            return Err(AgentError::unauthorized("Invalid or revoked token"));
        };
        device.last_seen = Some(Utc::now().to_rfc3339());
        let id = device.id.clone();
        self.persist(&next_state)?;
        *state = next_state;
        Ok(id)
    }

    pub async fn list_devices(&self, current_device_id: &str) -> Vec<DeviceInfo> {
        let mut devices: Vec<DeviceInfo> = self
            .state
            .read()
            .await
            .devices
            .iter()
            .map(|device| DeviceInfo {
                id: device.id.clone(),
                name: device.name.clone(),
                paired_at: device.paired_at.clone(),
                last_seen: device.last_seen.clone(),
                is_current: device.id == current_device_id,
            })
            .collect();
        devices.sort_by(|left, right| {
            right
                .is_current
                .cmp(&left.is_current)
                .then_with(|| device_activity_at(right).cmp(&device_activity_at(left)))
                .then_with(|| right.paired_at.cmp(&left.paired_at))
                .then_with(|| left.id.cmp(&right.id))
        });
        devices
    }

    pub async fn device_count(&self) -> usize {
        self.state.read().await.devices.len()
    }

    pub async fn revoke(&self, id: &str) -> Result<(), AgentError> {
        let mut state = self.state.write().await;
        let mut next_state = state.clone();
        let before = next_state.devices.len();
        next_state.devices.retain(|device| device.id != id);
        if next_state.devices.len() == before {
            return Err(AgentError::not_found("Device not found"));
        }
        self.persist(&next_state)?;
        *state = next_state;
        Ok(())
    }

    pub async fn revoke_other(
        &self,
        actor_device_id: &str,
        target_device_id: &str,
    ) -> Result<(), AgentError> {
        let mut state = self.state.write().await;
        let mut next_state = state.clone();
        if !next_state
            .devices
            .iter()
            .any(|device| device.id == actor_device_id)
        {
            return Err(AgentError::unauthorized("Invalid or revoked token"));
        }
        if actor_device_id == target_device_id {
            return Err(AgentError::conflict(
                "cannot_revoke_current_device",
                "Use the current-device revoke endpoint to revoke this authorization",
            ));
        }
        let before = next_state.devices.len();
        next_state
            .devices
            .retain(|device| device.id != target_device_id);
        if next_state.devices.len() == before {
            return Err(AgentError::not_found("Device not found"));
        }
        self.persist(&next_state)?;
        *state = next_state;
        Ok(())
    }

    pub async fn revoke_others(&self, current_device_id: &str) -> Result<usize, AgentError> {
        let mut state = self.state.write().await;
        let mut next_state = state.clone();
        if !next_state
            .devices
            .iter()
            .any(|device| device.id == current_device_id)
        {
            return Err(AgentError::unauthorized("Invalid or revoked token"));
        }
        let before = next_state.devices.len();
        next_state
            .devices
            .retain(|device| device.id == current_device_id);
        let revoked_count = before.saturating_sub(next_state.devices.len());
        self.persist(&next_state)?;
        *state = next_state;
        Ok(revoked_count)
    }

    fn persist(&self, state: &PersistedState) -> Result<(), AgentError> {
        persist_state(&self.path, state)
    }
}

fn device_activity_at(device: &DeviceInfo) -> Option<chrono::DateTime<chrono::FixedOffset>> {
    device
        .last_seen
        .as_deref()
        .and_then(|value| chrono::DateTime::parse_from_rfc3339(value).ok())
        .or_else(|| chrono::DateTime::parse_from_rfc3339(&device.paired_at).ok())
}

fn pairing_rate_limited() -> AgentError {
    AgentError::rate_limited(
        "pairing_rate_limited",
        "Too many invalid pairing codes; wait one minute and try again",
    )
}

fn stored_pairing_code(pairing: &PairingCode) -> StoredPairingCode {
    StoredPairingCode {
        code_hash: hash_token(&pairing.code),
        expires_at: pairing.expires_at.to_rfc3339(),
    }
}

fn retain_unexpired_pairing_codes(codes: &mut Vec<StoredPairingCode>) {
    let now = Utc::now();
    codes.retain(|stored| {
        chrono::DateTime::parse_from_rfc3339(&stored.expires_at)
            .map(|expires_at| expires_at.with_timezone(&Utc) > now)
            .unwrap_or(false)
    });
}

fn persist_state(path: &Path, state: &PersistedState) -> Result<(), AgentError> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|error| {
            AgentError::internal(format!(
                "Failed to create agent security directory: {error}"
            ))
        })?;
    }
    let temporary = path.with_extension(format!("{}.tmp", Uuid::new_v4()));
    let bytes = serde_json::to_vec_pretty(state)
        .map_err(|error| AgentError::internal(format!("Failed to encode state: {error}")))?;
    let write_result = (|| -> Result<(), AgentError> {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary).map_err(|error| {
            AgentError::internal(format!("Failed to create temporary agent state: {error}"))
        })?;
        set_private_permissions(&temporary)?;
        std::io::Write::write_all(&mut file, &bytes)
            .map_err(|error| AgentError::internal(format!("Failed to write state: {error}")))?;
        file.sync_all().map_err(|error| {
            AgentError::internal(format!("Failed to sync temporary agent state: {error}"))
        })?;
        std::fs::rename(&temporary, path)
            .map_err(|error| AgentError::internal(format!("Failed to save state: {error}")))?;
        Ok(())
    })();
    if write_result.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    write_result?;

    // Rename is the commit point. Directory sync is best-effort so a failure after
    // the rename cannot leave the on-disk state newer than the in-memory state.
    if let Some(parent) = path.parent() {
        let _ = std::fs::File::open(parent).and_then(|directory| directory.sync_all());
    }
    Ok(())
}

fn hash_token(token: &str) -> String {
    let digest = Sha256::digest(token.as_bytes());
    URL_SAFE_NO_PAD.encode(digest)
}

fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    if left.len() != right.len() {
        return false;
    }
    left.iter()
        .zip(right)
        .fold(0u8, |difference, (a, b)| difference | (a ^ b))
        == 0
}

fn set_private_permissions(path: &Path) -> Result<(), AgentError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).map_err(
            |error| AgentError::internal(format!("Failed to secure agent state: {error}")),
        )?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{
        hash_token, persist_state, AuthStore, PairingFailureLimiter, PersistedState,
        PAIRING_FAILURE_LIMIT, PAIRING_FAILURE_WINDOW_SECONDS,
    };
    use axum::http::StatusCode;
    use chrono::{Duration, Utc};
    use tempfile::tempdir;

    fn different_code(code: &str) -> String {
        match code {
            "00000000" => "00000001".to_string(),
            _ => "00000000".to_string(),
        }
    }

    async fn add_device(
        store: &AuthStore,
        name: &str,
        attempt_id: &str,
    ) -> crate::models::PairResponse {
        add_device_with_code(store, name, attempt_id).await.1
    }

    async fn add_device_with_code(
        store: &AuthStore,
        name: &str,
        attempt_id: &str,
    ) -> (String, crate::models::PairResponse) {
        let (code, _) = store.rotate_pairing_code().await.unwrap();
        let response = store
            .pair(
                &code,
                name,
                Some(attempt_id),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap();
        (code, response)
    }

    async fn assert_revoked_attempt_cannot_replay(
        store: &AuthStore,
        code: &str,
        name: &str,
        attempt_id: &str,
    ) {
        let error = store
            .pair(
                code,
                name,
                Some(attempt_id),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap_err();
        assert_eq!(error.status, StatusCode::UNAUTHORIZED);
        assert_eq!(
            error.message,
            "Cached pairing authorization was revoked; generate a new pairing code"
        );
        assert!(!store.pairing_attempts.read().await.contains_key(attempt_id));

        let repeated = store
            .pair(
                code,
                name,
                Some(attempt_id),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await;
        assert!(repeated.is_err());
    }

    #[test]
    fn pairing_failure_limit_expires_after_the_window() {
        let mut limiter = PairingFailureLimiter::default();
        let now = Utc::now();
        for _ in 0..PAIRING_FAILURE_LIMIT {
            limiter.record_failure(now);
        }

        assert!(limiter.is_limited(now + Duration::seconds(PAIRING_FAILURE_WINDOW_SECONDS - 1)));
        assert!(!limiter.is_limited(now + Duration::seconds(PAIRING_FAILURE_WINDOW_SECONDS)));
    }

    #[tokio::test]
    async fn accepts_the_previous_unexpired_code_after_one_restart() {
        let directory = tempdir().unwrap();
        let path = directory.path().join("agent.json");
        let first = AuthStore::load(path.clone()).unwrap();
        let (first_code, _) = first.pairing_code().await;
        drop(first);

        let second = AuthStore::load(path).unwrap();
        let response = second
            .pair(
                &first_code,
                "Test iPhone",
                Some("restart-attempt"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await;

        assert!(response.is_ok());
    }

    #[tokio::test]
    async fn replays_the_same_successful_pairing_attempt_without_a_duplicate_device() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let (code, _) = store.pairing_code().await;

        let first = store
            .pair(
                &code,
                "Test iPhone",
                Some("stable-attempt-id"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap();
        let invalid_code = different_code(&code);
        for attempt in 1..=PAIRING_FAILURE_LIMIT {
            let error = store
                .pair(
                    &invalid_code,
                    "Other iPhone",
                    Some(&format!("invalid-after-success-{attempt}")),
                    "Test Mac".to_string(),
                    "http://127.0.0.1:17890".to_string(),
                )
                .await
                .unwrap_err();
            if attempt == PAIRING_FAILURE_LIMIT {
                assert_eq!(error.status, StatusCode::TOO_MANY_REQUESTS);
            }
        }
        let retried = store
            .pair(
                &code,
                "Test iPhone",
                Some("stable-attempt-id"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap();

        assert_eq!(retried.device_id, first.device_id);
        assert_eq!(retried.token, first.token);
        assert_eq!(store.device_count().await, 1);
        assert!(!store.pairing_status().await.0);
        assert!(store.pairing_failures.read().await.failures.is_empty());
    }

    #[tokio::test]
    async fn successful_pairing_clears_recent_failures() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let (code, _) = store.pairing_code().await;
        let invalid_code = different_code(&code);

        for attempt in 1..PAIRING_FAILURE_LIMIT {
            let error = store
                .pair(
                    &invalid_code,
                    "Test iPhone",
                    Some(&format!("failure-before-success-{attempt}")),
                    "Test Mac".to_string(),
                    "http://127.0.0.1:17890".to_string(),
                )
                .await
                .unwrap_err();
            assert_eq!(error.status, StatusCode::UNAUTHORIZED);
        }

        store
            .pair(
                &code,
                "Test iPhone",
                Some("success-clears-failures"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap();

        assert!(store.pairing_failures.read().await.failures.is_empty());
    }

    #[tokio::test]
    async fn rotating_the_pairing_code_clears_the_failure_limit() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let (code, _) = store.pairing_code().await;
        let invalid_code = different_code(&code);

        for attempt in 1..=PAIRING_FAILURE_LIMIT {
            let error = store
                .pair(
                    &invalid_code,
                    "Test iPhone",
                    Some(&format!("failure-before-rotation-{attempt}")),
                    "Test Mac".to_string(),
                    "http://127.0.0.1:17890".to_string(),
                )
                .await
                .unwrap_err();
            if attempt == PAIRING_FAILURE_LIMIT {
                assert_eq!(error.status, StatusCode::TOO_MANY_REQUESTS);
                assert!(error.retryable);
            }
        }

        let (next_code, _) = store.rotate_pairing_code().await.unwrap();
        let response = store
            .pair(
                &next_code,
                "Test iPhone",
                Some("success-after-rotation"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await;

        assert!(response.is_ok());
    }

    #[tokio::test]
    async fn rejects_a_consumed_code_from_a_different_pairing_attempt() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let (code, _) = store.pairing_code().await;
        store
            .pair(
                &code,
                "First iPhone",
                Some("first-attempt"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap();

        let result = store
            .pair(
                &code,
                "Second iPhone",
                Some("second-attempt"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await;

        assert!(result.is_err());
        assert_eq!(store.device_count().await, 1);
    }

    #[tokio::test]
    async fn revoke_others_rolls_back_when_persistence_fails() {
        let directory = tempdir().unwrap();
        let state_directory = directory.path().join("state");
        let state_path = state_directory.join("agent.json");
        let store = AuthStore::load(state_path.clone()).unwrap();
        let (first_code, _) = store.pairing_code().await;
        let current = store
            .pair(
                &first_code,
                "Current iPhone",
                Some("rollback-current-attempt"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap();
        let (second_code, _) = store.rotate_pairing_code().await.unwrap();
        store
            .pair(
                &second_code,
                "Other iPhone",
                Some("rollback-other-attempt"),
                "Test Mac".to_string(),
                "http://127.0.0.1:17890".to_string(),
            )
            .await
            .unwrap();
        assert_eq!(store.device_count().await, 2);

        std::fs::remove_file(&state_path).unwrap();
        std::fs::remove_dir(&state_directory).unwrap();
        std::fs::write(&state_directory, b"blocks state directory recreation").unwrap();

        let error = store.revoke_others(&current.device_id).await.unwrap_err();
        assert_eq!(error.status, StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(store.device_count().await, 2);
        let devices = store.list_devices(&current.device_id).await;
        assert_eq!(devices.len(), 2);
        assert_eq!(devices.iter().filter(|device| device.is_current).count(), 1);
    }

    #[tokio::test]
    async fn revoked_actor_cannot_delete_the_last_remaining_device() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let actor = add_device(&store, "Actor iPhone", "revoked-actor").await;
        let target = add_device(&store, "Target iPhone", "last-target").await;

        store.revoke(&actor.device_id).await.unwrap();
        let error = store
            .revoke_other(&actor.device_id, &target.device_id)
            .await
            .unwrap_err();

        assert_eq!(error.status, StatusCode::UNAUTHORIZED);
        assert_eq!(store.device_count().await, 1);
        let remaining = store.list_devices(&target.device_id).await;
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].id, target.device_id);
    }

    #[tokio::test]
    async fn concurrent_revocations_never_remove_every_authorization() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let actor = add_device(&store, "Actor iPhone", "concurrent-actor").await;
        let target = add_device(&store, "Target iPhone", "concurrent-target").await;
        let revoker = add_device(&store, "Revoker iPhone", "concurrent-revoker").await;

        let (actor_result, revoker_result) = tokio::join!(
            store.revoke_other(&actor.device_id, &target.device_id),
            store.revoke_other(&revoker.device_id, &actor.device_id),
        );

        assert!(revoker_result.is_ok());
        assert!(actor_result.is_ok() || error_is_unauthorized(actor_result.as_ref().unwrap_err()));
        let devices = store.list_devices(&revoker.device_id).await;
        assert!(!devices.is_empty());
        assert!(devices.iter().any(|device| device.id == revoker.device_id));
    }

    fn error_is_unauthorized(error: &crate::error::AgentError) -> bool {
        error.status == StatusCode::UNAUTHORIZED
    }

    #[tokio::test]
    async fn dynamic_revocation_invalidates_the_pairing_attempt_cache() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let actor = add_device(&store, "Actor iPhone", "dynamic-revoker").await;
        let (target_code, target) =
            add_device_with_code(&store, "Target iPhone", "dynamic-revoked-attempt").await;

        store
            .revoke_other(&actor.device_id, &target.device_id)
            .await
            .unwrap();
        assert_revoked_attempt_cannot_replay(
            &store,
            &target_code,
            "Target iPhone",
            "dynamic-revoked-attempt",
        )
        .await;
    }

    #[tokio::test]
    async fn current_device_revocation_invalidates_the_pairing_attempt_cache() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let (code, device) =
            add_device_with_code(&store, "Current iPhone", "self-revoked-attempt").await;

        store.revoke(&device.device_id).await.unwrap();
        assert_revoked_attempt_cannot_replay(
            &store,
            &code,
            "Current iPhone",
            "self-revoked-attempt",
        )
        .await;
    }

    #[tokio::test]
    async fn batch_revocation_invalidates_removed_pairing_attempt_caches() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let current = add_device(&store, "Current iPhone", "batch-current").await;
        let (other_code, other) =
            add_device_with_code(&store, "Other iPhone", "batch-revoked-attempt").await;

        assert_eq!(store.revoke_others(&current.device_id).await.unwrap(), 1);
        assert_revoked_attempt_cannot_replay(
            &store,
            &other_code,
            "Other iPhone",
            "batch-revoked-attempt",
        )
        .await;
        assert_eq!(store.device_count().await, 1);
        assert_eq!(
            store.list_devices(&current.device_id).await[0].id,
            current.device_id
        );
        assert_ne!(current.device_id, other.device_id);
    }

    #[tokio::test]
    async fn token_hash_mismatch_invalidates_the_pairing_attempt_cache() {
        let directory = tempdir().unwrap();
        let store = AuthStore::load(directory.path().join("agent.json")).unwrap();
        let (code, device) =
            add_device_with_code(&store, "Current iPhone", "mismatched-token-attempt").await;
        {
            let mut state = store.state.write().await;
            let stored = state
                .devices
                .iter_mut()
                .find(|stored| stored.id == device.device_id)
                .unwrap();
            stored.token_hash = hash_token("different token");
        }

        assert_revoked_attempt_cannot_replay(
            &store,
            &code,
            "Current iPhone",
            "mismatched-token-attempt",
        )
        .await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn persisted_state_stays_private_after_atomic_replacement() {
        use std::os::unix::fs::PermissionsExt;

        let directory = tempdir().unwrap();
        let state_path = directory.path().join("agent.json");
        let store = AuthStore::load(state_path.clone()).unwrap();
        add_device(&store, "Current iPhone", "permissions-attempt").await;

        let mode = std::fs::metadata(&state_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let temporary_files = std::fs::read_dir(directory.path())
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| entry.file_name().to_string_lossy().ends_with(".tmp"))
            .count();
        assert_eq!(temporary_files, 0);
    }

    #[test]
    fn failed_atomic_replacement_removes_its_private_temporary_file() {
        let directory = tempdir().unwrap();
        let state_path = directory.path().join("agent.json");
        std::fs::create_dir(&state_path).unwrap();

        let error = persist_state(&state_path, &PersistedState::default()).unwrap_err();
        assert_eq!(error.status, StatusCode::INTERNAL_SERVER_ERROR);
        assert!(state_path.is_dir());
        let temporary_files = std::fs::read_dir(directory.path())
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| entry.file_name().to_string_lossy().ends_with(".tmp"))
            .count();
        assert_eq!(temporary_files, 0);
    }
}
