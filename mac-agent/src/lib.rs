pub mod api;
pub mod auth;
pub mod backend;
pub mod error;
pub mod models;
pub mod network;

use crate::api::{router, ApiState};
use crate::auth::AuthStore;
use crate::backend::{MockBackend, RealBackend, RemoteBackend};
use crate::error::AgentError;
use fs2::FileExt;
use qrcode::render::unicode;
use qrcode::QrCode;
use std::fs::{File, OpenOptions};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpStream, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use url::Url;

pub struct ServerOptions {
    pub bind: SocketAddr,
    pub public_base_url: Option<String>,
    pub allow_public_networks: bool,
    pub mock: bool,
    pub state_path: Option<PathBuf>,
}

pub async fn run(options: ServerOptions) -> Result<(), AgentError> {
    ensure_agent_port_idle(options.bind)?;
    let listener = tokio::net::TcpListener::bind(options.bind)
        .await
        .map_err(|error| AgentError::internal(format!("Failed to bind agent: {error}")))?;
    let backend: Arc<dyn RemoteBackend> = if options.mock {
        Arc::new(MockBackend::new())
    } else {
        Arc::new(RealBackend::open()?)
    };
    let state_path = options.state_path.unwrap_or_else(default_state_path);
    let _state_lock = acquire_state_lock(&state_path)?;
    let auth = Arc::new(AuthStore::load(state_path)?);
    let public_base_url = options
        .public_base_url
        .unwrap_or_else(|| default_public_base_url(options.bind));
    let state = ApiState {
        backend,
        auth: auth.clone(),
        public_base_url: public_base_url.clone(),
        allow_public_networks: options.allow_public_networks,
    };
    let (code, expires_at) = auth.pairing_code().await;
    print_pairing(&public_base_url, &code, &expires_at);
    tracing::info!(address = %options.bind, "CC Switch Remote Agent listening");
    axum::serve(
        listener,
        router(state).into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown_signal())
    .await
    .map_err(|error| AgentError::internal(format!("Agent server failed: {error}")))
}

fn ensure_agent_port_idle(bind: SocketAddr) -> Result<(), AgentError> {
    if bind.port() == 0 {
        return Ok(());
    }
    let probe_ip = match bind.ip() {
        IpAddr::V4(ip) if ip.is_unspecified() => IpAddr::V4(Ipv4Addr::LOCALHOST),
        IpAddr::V6(ip) if ip.is_unspecified() => IpAddr::V6(Ipv6Addr::LOCALHOST),
        ip => ip,
    };
    let probe = SocketAddr::new(probe_ip, bind.port());
    if TcpStream::connect_timeout(&probe, Duration::from_millis(250)).is_ok() {
        return Err(AgentError::internal(format!(
            "Port {} already has a responding service; stop the existing Agent first",
            bind.port()
        )));
    }
    Ok(())
}

fn acquire_state_lock(state_path: &Path) -> Result<File, AgentError> {
    if let Some(parent) = state_path.parent() {
        std::fs::create_dir_all(parent).map_err(|error| {
            AgentError::internal(format!(
                "Failed to create agent security directory: {error}"
            ))
        })?;
    }
    let lock_path = state_path.with_extension("lock");
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(&lock_path)
        .map_err(|error| {
            AgentError::internal(format!("Failed to open agent state lock: {error}"))
        })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&lock_path, std::fs::Permissions::from_mode(0o600)).map_err(
            |error| AgentError::internal(format!("Failed to secure agent state lock: {error}")),
        )?;
    }
    FileExt::try_lock_exclusive(&file).map_err(|_| {
        AgentError::internal("Another CC Switch Remote Agent is already using this security state")
    })?;
    Ok(file)
}

pub fn default_state_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".cc-switch")
        .join("remote-agent.json")
}

pub fn default_public_base_url(bind: SocketAddr) -> String {
    let ip = if bind.ip().is_unspecified() {
        local_ip().unwrap_or(IpAddr::V4(Ipv4Addr::LOCALHOST))
    } else {
        bind.ip()
    };
    format!("http://{ip}:{}", bind.port())
}

fn local_ip() -> Option<IpAddr> {
    #[cfg(target_os = "macos")]
    if let Some(address) = macos_lan_ip() {
        return Some(IpAddr::V4(address));
    }

    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("1.1.1.1:80").ok()?;
    let address = socket.local_addr().ok()?.ip();
    match address {
        IpAddr::V4(address) if usable_lan_ipv4(address) => Some(IpAddr::V4(address)),
        IpAddr::V6(address) if !address.is_unspecified() && !address.is_loopback() => {
            Some(IpAddr::V6(address))
        }
        _ => None,
    }
}

#[cfg(target_os = "macos")]
fn macos_lan_ip() -> Option<Ipv4Addr> {
    (0..=9).find_map(|index| {
        let interface = format!("en{index}");
        let output = std::process::Command::new("/usr/sbin/ipconfig")
            .args(["getifaddr", interface.as_str()])
            .output()
            .ok()?;
        if !output.status.success() {
            return None;
        }
        let address = String::from_utf8(output.stdout)
            .ok()?
            .trim()
            .parse::<Ipv4Addr>()
            .ok()?;
        usable_lan_ipv4(address).then_some(address)
    })
}

fn usable_lan_ipv4(address: Ipv4Addr) -> bool {
    let [first, second, _, _] = address.octets();
    !address.is_unspecified()
        && !address.is_loopback()
        && !address.is_link_local()
        && !address.is_multicast()
        && address != Ipv4Addr::BROADCAST
        && !(first == 198 && matches!(second, 18 | 19))
}

fn print_pairing(base_url: &str, code: &str, expires_at: &str) {
    let mut uri = Url::parse("ccswitchremote://pair").expect("static pairing URL");
    uri.query_pairs_mut()
        .append_pair("baseURL", base_url)
        .append_pair("code", code);
    println!("\nCC Switch Remote pairing");
    println!("Server: {base_url}");
    println!("Code:   {code}");
    println!("Expires: {expires_at}");
    println!("URI:    {uri}\n");
    if let Ok(qr) = QrCode::new(uri.as_str().as_bytes()) {
        let rendered = qr
            .render::<unicode::Dense1x2>()
            .dark_color(unicode::Dense1x2::Dark)
            .light_color(unicode::Dense1x2::Light)
            .quiet_zone(true)
            .build();
        println!("{rendered}");
    }
}

async fn shutdown_signal() {
    let _ = tokio::signal::ctrl_c().await;
}

#[cfg(test)]
mod tests {
    use super::{acquire_state_lock, run, usable_lan_ipv4, ServerOptions};
    use std::net::{Ipv4Addr, SocketAddr};
    use tempfile::tempdir;

    #[test]
    fn lan_address_filter_rejects_virtual_and_non_routable_addresses() {
        assert!(!usable_lan_ipv4(Ipv4Addr::new(198, 19, 0, 1)));
        assert!(!usable_lan_ipv4(Ipv4Addr::LOCALHOST));
        assert!(!usable_lan_ipv4(Ipv4Addr::new(169, 254, 1, 1)));
    }

    #[test]
    fn lan_address_filter_accepts_physical_network_addresses() {
        assert!(usable_lan_ipv4(Ipv4Addr::new(192, 168, 1, 5)));
        assert!(usable_lan_ipv4(Ipv4Addr::new(10, 0, 0, 20)));
    }

    #[tokio::test]
    async fn occupied_port_does_not_create_or_rotate_pairing_state() {
        let occupied = tokio::net::TcpListener::bind("0.0.0.0:0").await.unwrap();
        let bind = SocketAddr::from((Ipv4Addr::LOCALHOST, occupied.local_addr().unwrap().port()));
        let directory = tempdir().unwrap();
        let state_path = directory.path().join("agent.json");

        let result = run(ServerOptions {
            bind,
            public_base_url: Some(format!("http://{bind}")),
            allow_public_networks: true,
            mock: true,
            state_path: Some(state_path.clone()),
        })
        .await;

        assert!(result.is_err());
        assert!(!state_path.exists());
    }

    #[test]
    fn prevents_two_agents_from_using_the_same_security_state() {
        let directory = tempdir().unwrap();
        let state_path = directory.path().join("agent.json");
        let first = acquire_state_lock(&state_path).unwrap();

        assert!(acquire_state_lock(&state_path).is_err());

        drop(first);
        assert!(acquire_state_lock(&state_path).is_ok());
    }
}
