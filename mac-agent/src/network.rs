use serde::Deserialize;
use serde_json::Value;
use std::env;
use std::io::Read;
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::thread;
use std::time::{Duration, Instant};
use url::Url;

#[cfg(unix)]
use std::os::unix::process::CommandExt;

const DEFAULT_HTTPS_PORT: u16 = 443;
const MACOS_APP_CLI: &str = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
const COMMAND_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Debug, Clone)]
pub struct TailscaleInspection {
    pub cli_path: PathBuf,
    pub dns_name: String,
    pub public_base_url: String,
    pub backend_state: String,
    pub online: bool,
    existing_handler: ExistingHandler,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ExistingHandler {
    None,
    Proxy(String),
    Other(String),
    PortConflict,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct TailscaleStatus {
    #[serde(default)]
    backend_state: String,
    #[serde(rename = "Self")]
    self_node: Option<TailscaleSelf>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct TailscaleSelf {
    #[serde(default, rename = "DNSName")]
    dns_name: String,
    #[serde(default)]
    online: bool,
}

pub fn inspect_tailscale(
    cli_override: Option<&Path>,
    https_port: u16,
) -> Result<TailscaleInspection, String> {
    let cli_path = find_tailscale_cli(cli_override)?;
    let status_output = run(&cli_path, &["status", "--json"])?;
    if !status_output.status.success() {
        return Err(command_error("无法读取 Tailscale 状态", &status_output));
    }

    let status: TailscaleStatus = serde_json::from_slice(&status_output.stdout)
        .map_err(|error| format!("Tailscale 状态不是有效 JSON：{error}"))?;
    if status.backend_state != "Running" {
        return Err(format!(
            "Tailscale 尚未连接（当前状态：{}）。请先打开 Tailscale 并登录同一个 Tailnet。",
            display_or_unknown(&status.backend_state)
        ));
    }
    let node = status
        .self_node
        .ok_or_else(|| "Tailscale 状态缺少本机信息，请更新 Tailscale 后重试。".to_string())?;
    let dns_name = normalize_dns_name(&node.dns_name)?;
    if !node.online {
        return Err("Tailscale 已启动，但本机当前离线。请检查网络后重试。".to_string());
    }

    let public_base_url = tailscale_base_url(&dns_name, https_port);
    let existing_handler = read_existing_handler(&cli_path, &dns_name, https_port)?;
    Ok(TailscaleInspection {
        cli_path,
        dns_name,
        public_base_url,
        backend_state: status.backend_state,
        online: node.online,
        existing_handler,
    })
}

pub fn configure_tailscale_serve(
    inspection: &TailscaleInspection,
    https_port: u16,
    target: &str,
) -> Result<bool, String> {
    let expected = normalize_proxy_target(target);
    match &inspection.existing_handler {
        ExistingHandler::Proxy(existing) if normalize_proxy_target(existing) == expected => {
            return Ok(false);
        }
        ExistingHandler::Proxy(existing) => {
            return Err(format!(
                "Tailscale Serve 的 HTTPS 端口 {https_port} 已转发到 {existing}。为避免覆盖现有服务，请改用 --tailscale-https-port 指定其他端口。"
            ));
        }
        ExistingHandler::Other(kind) => {
            return Err(format!(
                "Tailscale Serve 的 HTTPS 端口 {https_port} 已被 {kind} 占用。为避免覆盖现有服务，请改用 --tailscale-https-port 指定其他端口。"
            ));
        }
        ExistingHandler::PortConflict => {
            return Err(format!(
                "Tailscale Serve 端口 {https_port} 已用于其他 TCP 服务。为避免覆盖现有服务，请改用 --tailscale-https-port 指定其他端口。"
            ));
        }
        ExistingHandler::None => {}
    }

    let https_flag = format!("--https={https_port}");
    let output = run(
        &inspection.cli_path,
        &["serve", "--bg", "--yes", &https_flag, target],
    )?;
    if !output.status.success() {
        return Err(command_error("无法配置 Tailscale Serve HTTPS", &output));
    }
    Ok(true)
}

pub fn remove_tailscale_serve(
    inspection: &TailscaleInspection,
    https_port: u16,
    target: &str,
) -> Result<bool, String> {
    let expected = normalize_proxy_target(target);
    match &inspection.existing_handler {
        ExistingHandler::None => return Ok(false),
        ExistingHandler::Proxy(existing) if normalize_proxy_target(existing) == expected => {}
        ExistingHandler::Proxy(existing) => {
            return Err(format!(
                "拒绝移除 Tailscale Serve：HTTPS 端口 {https_port} 当前转发到 {existing}，不是本项目的 {target}。"
            ));
        }
        ExistingHandler::Other(kind) => {
            return Err(format!(
                "拒绝移除 Tailscale Serve：HTTPS 端口 {https_port} 当前由{kind}占用。"
            ));
        }
        ExistingHandler::PortConflict => {
            return Err(format!(
                "拒绝移除 Tailscale Serve：端口 {https_port} 当前由其他 TCP 服务占用。"
            ));
        }
    }

    let https_flag = format!("--https={https_port}");
    let output = run(&inspection.cli_path, &["serve", &https_flag, "off"])?;
    if !output.status.success() {
        return Err(command_error(
            "无法移除本项目的 Tailscale Serve HTTPS",
            &output,
        ));
    }
    Ok(true)
}

pub fn validate_base_url(value: &str, require_https: bool) -> Result<String, String> {
    let trimmed = value.trim();
    let parsed = Url::parse(trimmed).map_err(|error| format!("Server URL 无效：{error}"))?;
    if parsed.scheme() != "http" && parsed.scheme() != "https" {
        return Err("Server URL 只支持 http:// 或 https://。".to_string());
    }
    if require_https && parsed.scheme() != "https" {
        return Err("远程访问必须使用 https://，不能通过公网传输明文 Token。".to_string());
    }
    if parsed.host_str().is_none() {
        return Err("Server URL 缺少主机名或 IP 地址。".to_string());
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("Server URL 不能包含用户名或密码。".to_string());
    }
    if parsed.path() != "/" || parsed.query().is_some() || parsed.fragment().is_some() {
        return Err("Server URL 必须是根地址，不能包含路径、查询参数或片段。".to_string());
    }
    Ok(trimmed.trim_end_matches('/').to_string())
}

pub fn ensure_port_available(address: SocketAddr) -> Result<(), String> {
    if address.port() != 0
        && TcpStream::connect_timeout(&address, Duration::from_millis(200)).is_ok()
    {
        return Err(format!(
            "{address} 已有服务响应。请先停止占用该端口的旧 Agent；Tailscale Serve 尚未被修改。"
        ));
    }
    let probe = TcpListener::bind(address)
        .map_err(|error| format!("无法使用 {address}：{error}。Tailscale Serve 尚未被修改。"))?;
    drop(probe);
    Ok(())
}

pub fn print_tailscale_report(inspection: &TailscaleInspection, https_port: u16) {
    println!("Tailscale 远程访问预检通过");
    println!("CLI:       {}", inspection.cli_path.display());
    println!("状态:      {}", inspection.backend_state);
    println!("本机在线:  {}", if inspection.online { "是" } else { "否" });
    println!("MagicDNS:  {}", inspection.dns_name);
    println!("App URL:   {}", inspection.public_base_url);
    match &inspection.existing_handler {
        ExistingHandler::None => println!("HTTPS {https_port}: 尚未配置，将在启动 Agent 时创建"),
        ExistingHandler::Proxy(target) => {
            println!("HTTPS {https_port}: 已转发到 {target}")
        }
        ExistingHandler::Other(kind) => println!("HTTPS {https_port}: 已被 {kind} 占用"),
        ExistingHandler::PortConflict => println!("HTTPS {https_port}: 已被 TCP 服务占用"),
    }
}

fn find_tailscale_cli(cli_override: Option<&Path>) -> Result<PathBuf, String> {
    if let Some(path) = cli_override {
        return executable_path(path)
            .ok_or_else(|| format!("指定的 Tailscale CLI 不存在或不可执行：{}", path.display()));
    }

    if let Some(path) = env::var_os("TAILSCALE_BIN") {
        let path = PathBuf::from(path);
        if let Some(path) = executable_path(&path) {
            return Ok(path);
        }
    }

    if let Some(path) = find_in_path("tailscale") {
        return Ok(path);
    }
    // Homebrew's command-line wrapper behaves reliably from launchd. Some versions of the
    // app-bundle executable emit a GUI launch error (with exit status 0) when called directly
    // from a background process, so keep it as the final fallback.
    for candidate in [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        MACOS_APP_CLI,
    ] {
        if let Some(path) = executable_path(Path::new(candidate)) {
            return Ok(path);
        }
    }

    Err(
        "未找到 Tailscale。请在 Mac 和 iPhone 安装 Tailscale、登录同一个 Tailnet，然后重试。下载地址：https://tailscale.com/download"
            .to_string(),
    )
}

fn find_in_path(name: &str) -> Option<PathBuf> {
    let path = env::var_os("PATH")?;
    env::split_paths(&path)
        .map(|directory| directory.join(name))
        .find_map(|candidate| executable_path(&candidate))
}

fn executable_path(path: &Path) -> Option<PathBuf> {
    let metadata = path.metadata().ok()?;
    if !metadata.is_file() {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if metadata.permissions().mode() & 0o111 == 0 {
            return None;
        }
    }
    Some(path.to_path_buf())
}

fn read_existing_handler(
    cli_path: &Path,
    dns_name: &str,
    https_port: u16,
) -> Result<ExistingHandler, String> {
    let output = run(cli_path, &["serve", "status", "--json"])?;
    if !output.status.success() {
        return Err(command_error("无法检查现有 Tailscale Serve 配置", &output));
    }
    if output.stdout.iter().all(u8::is_ascii_whitespace) {
        return Ok(ExistingHandler::None);
    }
    let config: Value = serde_json::from_slice(&output.stdout)
        .map_err(|error| format!("Tailscale Serve 配置不是有效 JSON：{error}"))?;
    Ok(existing_handler(&config, dns_name, https_port))
}

fn existing_handler(config: &Value, dns_name: &str, https_port: u16) -> ExistingHandler {
    let expected_host = dns_name.trim_end_matches('.');
    let port = https_port.to_string();
    if let Some(web) = object_field(config, "Web") {
        for (host_port, server) in web {
            let Some((host, configured_port)) = host_port.rsplit_once(':') else {
                continue;
            };
            if host.trim_matches(['[', ']']).trim_end_matches('.') != expected_host
                || configured_port != port
            {
                continue;
            }
            let handlers = object_field(server, "Handlers");
            let Some(root) = handlers.and_then(|handlers| handlers.get("/")) else {
                return ExistingHandler::None;
            };
            if let Some(proxy) = string_field(root, "Proxy") {
                return ExistingHandler::Proxy(proxy.to_string());
            }
            if string_field(root, "Path").is_some() {
                return ExistingHandler::Other("文件服务".to_string());
            }
            if string_field(root, "Text").is_some() {
                return ExistingHandler::Other("文本服务".to_string());
            }
            return ExistingHandler::Other("其他 Web 服务".to_string());
        }
    }

    if let Some(tcp) = object_field(config, "TCP") {
        if let Some(handler) = tcp.get(&port) {
            let is_https = bool_field(handler, "HTTPS").unwrap_or(false);
            if !is_https {
                return ExistingHandler::PortConflict;
            }
        }
    }
    ExistingHandler::None
}

fn object_field<'a>(value: &'a Value, name: &str) -> Option<&'a serde_json::Map<String, Value>> {
    value
        .get(name)
        .or_else(|| value.get(name.to_ascii_lowercase()))
        .and_then(Value::as_object)
}

fn string_field<'a>(value: &'a Value, name: &str) -> Option<&'a str> {
    value
        .get(name)
        .or_else(|| value.get(name.to_ascii_lowercase()))
        .and_then(Value::as_str)
}

fn bool_field(value: &Value, name: &str) -> Option<bool> {
    value
        .get(name)
        .or_else(|| value.get(name.to_ascii_lowercase()))
        .and_then(Value::as_bool)
}

fn normalize_dns_name(value: &str) -> Result<String, String> {
    let dns_name = value.trim().trim_end_matches('.');
    if dns_name.is_empty()
        || dns_name.contains(char::is_whitespace)
        || dns_name.contains('/')
        || dns_name.contains(':')
    {
        return Err("Tailscale 返回的 MagicDNS 名称无效。".to_string());
    }
    let probe = Url::parse(&format!("https://{dns_name}"))
        .map_err(|_| "Tailscale 返回的 MagicDNS 名称无效。".to_string())?;
    if probe.host_str() != Some(dns_name) {
        return Err("Tailscale 返回的 MagicDNS 名称无效。".to_string());
    }
    Ok(dns_name.to_string())
}

fn tailscale_base_url(dns_name: &str, https_port: u16) -> String {
    if https_port == DEFAULT_HTTPS_PORT {
        format!("https://{dns_name}")
    } else {
        format!("https://{dns_name}:{https_port}")
    }
}

fn normalize_proxy_target(value: &str) -> String {
    value.trim().trim_end_matches('/').to_ascii_lowercase()
}

fn run(path: &Path, args: &[&str]) -> Result<Output, String> {
    let mut command = Command::new(path);
    command
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(unix)]
    command.process_group(0);
    let mut child = command
        .spawn()
        .map_err(|error| format!("无法执行 {}：{error}", path.display()))?;
    let mut stdout = child
        .stdout
        .take()
        .ok_or_else(|| format!("无法读取 {} 的标准输出。", path.display()))?;
    let mut stderr = child
        .stderr
        .take()
        .ok_or_else(|| format!("无法读取 {} 的错误输出。", path.display()))?;
    let stdout_reader = thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = stdout.read_to_end(&mut bytes);
        (result, bytes)
    });
    let stderr_reader = thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = stderr.read_to_end(&mut bytes);
        (result, bytes)
    });

    let started = Instant::now();
    let status = loop {
        if let Some(status) = child
            .try_wait()
            .map_err(|error| format!("无法等待 {}：{error}", path.display()))?
        {
            break status;
        }
        if started.elapsed() >= COMMAND_TIMEOUT {
            terminate_child_tree(&mut child);
            let status = child
                .wait()
                .map_err(|error| format!("无法终止超时命令 {}：{error}", path.display()))?;
            let stdout = join_reader(stdout_reader, path, "标准输出")?;
            let stderr = join_reader(stderr_reader, path, "错误输出")?;
            let output = Output {
                status,
                stdout,
                stderr,
            };
            let detail = output_detail(&output);
            return Err(command_timeout_error(path, &detail));
        }
        thread::sleep(Duration::from_millis(50));
    };

    let stdout = join_reader(stdout_reader, path, "标准输出")?;
    let stderr = join_reader(stderr_reader, path, "错误输出")?;
    Ok(Output {
        status,
        stdout,
        stderr,
    })
}

fn terminate_child_tree(child: &mut std::process::Child) {
    #[cfg(unix)]
    {
        let process_group = format!("-{}", child.id());
        let _ = Command::new("/bin/kill")
            .args(["-TERM", &process_group])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        thread::sleep(Duration::from_millis(200));
        let _ = Command::new("/bin/kill")
            .args(["-KILL", &process_group])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
    #[cfg(not(unix))]
    {
        let _ = child.kill();
    }
}

fn join_reader(
    reader: thread::JoinHandle<(std::io::Result<usize>, Vec<u8>)>,
    path: &Path,
    stream_name: &str,
) -> Result<Vec<u8>, String> {
    let (result, bytes) = reader
        .join()
        .map_err(|_| format!("读取 {} 的{stream_name}时线程异常退出。", path.display()))?;
    result.map_err(|error| format!("读取 {} 的{stream_name}失败：{error}", path.display()))?;
    Ok(bytes)
}

fn command_error(prefix: &str, output: &Output) -> String {
    let detail = output_detail(output);
    if detail.is_empty() {
        format!("{prefix}（退出状态：{}）", output.status)
    } else {
        format!("{prefix}：{detail}")
    }
}

fn command_timeout_error(path: &Path, detail: &str) -> String {
    if detail.contains("Serve is not enabled on your tailnet")
        && detail.contains("https://login.tailscale.com/f/serve")
    {
        return format!(
            "Tailscale Serve 尚未在当前 Tailnet 中授权。请打开下面的管理员授权链接；完成后重新运行同一条 tailscale 启动命令：\n{detail}"
        );
    }

    let suffix = if detail.is_empty() {
        String::new()
    } else {
        format!("\n{detail}")
    };
    format!(
        "执行 {} 超过 {} 秒，已终止等待中的子进程。{suffix}",
        path.display(),
        COMMAND_TIMEOUT.as_secs()
    )
}

fn output_detail(output: &Output) -> String {
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if !stderr.is_empty() {
        stderr
    } else {
        stdout
    }
}

fn display_or_unknown(value: &str) -> &str {
    if value.is_empty() {
        "未知"
    } else {
        value
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_tailscale_status_and_normalizes_dns_name() {
        let status: TailscaleStatus = serde_json::from_value(serde_json::json!({
            "BackendState": "Running",
            "Self": {
                "DNSName": "studio.example.ts.net.",
                "Online": true
            }
        }))
        .unwrap();
        assert_eq!(status.backend_state, "Running");
        let node = status.self_node.unwrap();
        assert!(node.online);
        assert_eq!(
            normalize_dns_name(&node.dns_name).unwrap(),
            "studio.example.ts.net"
        );
    }

    #[test]
    fn detects_matching_existing_proxy() {
        let config = serde_json::json!({
            "TCP": {"443": {"HTTPS": true}},
            "Web": {
                "studio.example.ts.net:443": {
                    "Handlers": {
                        "/": {"Proxy": "http://127.0.0.1:17890"}
                    }
                }
            }
        });
        assert_eq!(
            existing_handler(&config, "studio.example.ts.net", 443),
            ExistingHandler::Proxy("http://127.0.0.1:17890".to_string())
        );
    }

    #[test]
    fn detects_existing_web_and_tcp_conflicts() {
        let web = serde_json::json!({
            "Web": {
                "studio.example.ts.net:443": {
                    "Handlers": {"/": {"Text": "hello"}}
                }
            }
        });
        assert_eq!(
            existing_handler(&web, "studio.example.ts.net", 443),
            ExistingHandler::Other("文本服务".to_string())
        );

        let tcp = serde_json::json!({"TCP": {"8443": {"TCPForward": "localhost:3000"}}});
        assert_eq!(
            existing_handler(&tcp, "studio.example.ts.net", 8443),
            ExistingHandler::PortConflict
        );
    }

    #[test]
    fn validates_remote_base_urls() {
        assert_eq!(
            validate_base_url("https://studio.example.ts.net/", true).unwrap(),
            "https://studio.example.ts.net"
        );
        assert!(validate_base_url("http://studio.example.ts.net", true).is_err());
        assert!(validate_base_url("https://user@studio.example.ts.net", true).is_err());
        assert!(validate_base_url("https://studio.example.ts.net/api", true).is_err());
    }

    #[test]
    fn formats_non_default_https_port() {
        assert_eq!(
            tailscale_base_url("studio.example.ts.net", 8443),
            "https://studio.example.ts.net:8443"
        );
    }

    #[test]
    fn detects_an_occupied_loopback_port() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        assert!(ensure_port_available(address).is_err());
        drop(listener);
        assert!(ensure_port_available(address).is_ok());
    }

    #[test]
    fn explains_pending_tailscale_serve_authorization() {
        let detail = "Serve is not enabled on your tailnet.\nTo enable, visit:\nhttps://login.tailscale.com/f/serve?node=test";
        let error = command_timeout_error(Path::new("/usr/local/bin/tailscale"), detail);

        assert!(error.contains("Tailscale Serve 尚未在当前 Tailnet 中授权"));
        assert!(error.contains("完成后重新运行同一条 tailscale 启动命令"));
        assert!(error.contains("https://login.tailscale.com/f/serve?node=test"));
        assert!(!error.contains("超过 15 秒"));
    }
}
