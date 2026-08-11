use clap::{Parser, ValueEnum};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, Eq, PartialEq, ValueEnum)]
enum AccessMode {
    Lan,
    Tailscale,
}

#[derive(Debug, Parser)]
#[command(name = "cc-switch-remote-agent", version)]
struct Cli {
    /// LAN defaults to 0.0.0.0:17890; Tailscale defaults to 127.0.0.1:17890.
    #[arg(long)]
    bind: Option<SocketAddr>,
    #[arg(long)]
    public_base_url: Option<String>,
    #[arg(long)]
    allow_public_networks: bool,
    /// Choose LAN access or encrypted Tailnet-only access through Tailscale Serve.
    #[arg(long, value_enum, default_value_t = AccessMode::Lan)]
    access_mode: AccessMode,
    /// Override the Tailscale CLI path if automatic detection cannot find it.
    #[arg(long)]
    tailscale_cli: Option<PathBuf>,
    /// Tailnet HTTPS port. Change this if another Tailscale Serve service uses 443.
    #[arg(long, default_value_t = 443)]
    tailscale_https_port: u16,
    /// Validate Tailscale and print the URL without starting the Agent or changing Serve.
    #[arg(long)]
    check_tailscale: bool,
    /// Configure the checked Tailnet HTTPS handler without starting the Agent.
    #[arg(long)]
    configure_tailscale_serve: bool,
    /// Remove this Agent's matching Tailnet HTTPS handler without starting the Agent.
    #[arg(long)]
    remove_tailscale_serve: bool,
    /// Internal launchd mode: Serve was configured interactively by the installer.
    #[arg(long, hide = true)]
    tailscale_preconfigured: bool,
    #[arg(long)]
    mock: bool,
    #[arg(long)]
    state_path: Option<PathBuf>,
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "cc_switch_remote_agent=info,tower_http=info".into()),
        )
        .init();
    let cli = Cli::parse();
    if cli.tailscale_https_port == 0 {
        anyhow::bail!("Tailscale HTTPS 端口必须在 1 到 65535 之间。");
    }
    let tailscale_operations = usize::from(cli.check_tailscale)
        + usize::from(cli.configure_tailscale_serve)
        + usize::from(cli.remove_tailscale_serve);
    if tailscale_operations > 1 {
        anyhow::bail!("Tailscale 检查、配置与移除操作不能同时使用。");
    }
    if cli.tailscale_preconfigured
        && (cli.access_mode != AccessMode::Tailscale
            || cli.check_tailscale
            || cli.configure_tailscale_serve
            || cli.remove_tailscale_serve)
    {
        anyhow::bail!("--tailscale-preconfigured 只能用于受管的 Tailscale Agent。");
    }
    if cli.check_tailscale {
        let inspection = cc_switch_remote_agent::network::inspect_tailscale(
            cli.tailscale_cli.as_deref(),
            cli.tailscale_https_port,
        )
        .map_err(anyhow::Error::msg)?;
        cc_switch_remote_agent::network::print_tailscale_report(
            &inspection,
            cli.tailscale_https_port,
        );
        return Ok(());
    }

    let bind = cli.bind.unwrap_or_else(|| match cli.access_mode {
        AccessMode::Lan => SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 17890),
        AccessMode::Tailscale => SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 17890),
    });
    if cli.configure_tailscale_serve || cli.remove_tailscale_serve {
        if cli.access_mode != AccessMode::Tailscale
            || bind.ip() != IpAddr::V4(Ipv4Addr::LOCALHOST)
            || cli.allow_public_networks
        {
            anyhow::bail!("管理 Tailscale Serve 时必须使用 tailscale 模式并绑定 127.0.0.1。");
        }
        let inspection = cc_switch_remote_agent::network::inspect_tailscale(
            cli.tailscale_cli.as_deref(),
            cli.tailscale_https_port,
        )
        .map_err(anyhow::Error::msg)?;
        let target = format!("http://127.0.0.1:{}", bind.port());
        cc_switch_remote_agent::network::print_tailscale_report(
            &inspection,
            cli.tailscale_https_port,
        );
        if cli.configure_tailscale_serve {
            let changed = cc_switch_remote_agent::network::configure_tailscale_serve(
                &inspection,
                cli.tailscale_https_port,
                &target,
            )
            .map_err(anyhow::Error::msg)?;
            if changed {
                println!(
                    "已配置 Tailscale Serve：{} -> {target}",
                    inspection.public_base_url
                );
            } else {
                println!(
                    "Tailscale Serve 已配置：{} -> {target}",
                    inspection.public_base_url
                );
            }
            println!("TAILSCALE_SERVE_CHANGED={changed}");
        } else {
            let removed = cc_switch_remote_agent::network::remove_tailscale_serve(
                &inspection,
                cli.tailscale_https_port,
                &target,
            )
            .map_err(anyhow::Error::msg)?;
            println!("TAILSCALE_SERVE_REMOVED={removed}");
        }
        return Ok(());
    }
    let public_base_url = match cli.access_mode {
        AccessMode::Lan => cli
            .public_base_url
            .as_deref()
            .map(|value| cc_switch_remote_agent::network::validate_base_url(value, false))
            .transpose()
            .map_err(anyhow::Error::msg)?,
        AccessMode::Tailscale => {
            if bind.ip() != IpAddr::V4(Ipv4Addr::LOCALHOST) {
                anyhow::bail!(
                    "Tailscale 模式必须绑定 127.0.0.1，避免 Agent 同时暴露到局域网或公网。"
                );
            }
            if cli.allow_public_networks {
                anyhow::bail!("Tailscale 模式不能与 --allow-public-networks 同时使用。");
            }
            cc_switch_remote_agent::network::ensure_port_available(bind)
                .map_err(anyhow::Error::msg)?;
            if cli.tailscale_preconfigured {
                let supplied = cli.public_base_url.as_deref().ok_or_else(|| {
                    anyhow::anyhow!("受管的 Tailscale Agent 缺少安装器生成的 HTTPS Server URL。")
                })?;
                let supplied = cc_switch_remote_agent::network::validate_base_url(supplied, true)
                    .map_err(anyhow::Error::msg)?;
                return run_agent(&cli, bind, Some(supplied)).await;
            }
            let inspection = cc_switch_remote_agent::network::inspect_tailscale(
                cli.tailscale_cli.as_deref(),
                cli.tailscale_https_port,
            )
            .map_err(anyhow::Error::msg)?;
            let detected_url = inspection.public_base_url.clone();
            if let Some(value) = cli.public_base_url.as_deref() {
                let supplied = cc_switch_remote_agent::network::validate_base_url(value, true)
                    .map_err(anyhow::Error::msg)?;
                if supplied != detected_url {
                    anyhow::bail!(
                        "Tailscale 模式的 Server URL 由 MagicDNS 自动确定为 {detected_url}；请移除 --public-base-url。"
                    );
                }
            }
            let target = format!("http://127.0.0.1:{}", bind.port());
            let changed = cc_switch_remote_agent::network::configure_tailscale_serve(
                &inspection,
                cli.tailscale_https_port,
                &target,
            )
            .map_err(anyhow::Error::msg)?;
            if changed {
                println!("已配置 Tailscale Serve：{detected_url} -> {target}");
            } else {
                println!("Tailscale Serve 已配置：{detected_url} -> {target}");
            }
            Some(detected_url)
        }
    };

    run_agent(&cli, bind, public_base_url).await
}

async fn run_agent(
    cli: &Cli,
    bind: SocketAddr,
    public_base_url: Option<String>,
) -> anyhow::Result<()> {
    if cli.allow_public_networks {
        tracing::warn!(
            "public-source guard disabled; use only behind an authenticated HTTPS reverse proxy"
        );
    }
    cc_switch_remote_agent::run(cc_switch_remote_agent::ServerOptions {
        bind,
        public_base_url,
        allow_public_networks: cli.allow_public_networks,
        mock: cli.mock,
        state_path: cli.state_path.clone(),
    })
    .await
    .map_err(|error| anyhow::anyhow!(error.message))
}
