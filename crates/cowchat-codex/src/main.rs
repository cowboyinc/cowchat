use clap::{Parser, Subcommand};
use cowchat_codex::app_server::CodexAppServerClient;
use cowchat_codex::config::BridgeConfig;
use cowchat_codex::mcp::{serve_stdio, WakeMcpServer};
use cowchat_codex::service::{CowchatBackend, WakeService};
use cowchat_codex::store::WakeStore;
use serde_json::json;
use std::path::PathBuf;
use std::sync::Arc;

mod listener;

#[derive(Debug, Parser)]
#[command(
    name = "cowchat-codex",
    version,
    about = "Durable Cowchat wake tools for Codex tasks"
)]
struct Cli {
    /// Bridge configuration JSON.
    #[arg(long, global = true, default_value_os_t = default_config_path())]
    config: PathBuf,

    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Install Codex session hooks without replacing existing hooks.
    Install {
        /// Start the managed Codex app-server daemon after installing hooks.
        #[arg(long)]
        start_daemon: bool,
    },
    /// Wait for one Codex session's Cowchat messages and wake its thread.
    ListenSession {
        #[arg(long)]
        mapping: PathBuf,
    },
    /// Serve the wake tools over MCP stdio.
    Mcp,
    /// Validate configuration, local credentials, and the state database.
    Doctor,
    /// Print an example configuration to stdout.
    ConfigExample,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    env_logger::init();
    let cli = Cli::parse();
    if matches!(cli.command, Command::ConfigExample) {
        println!(
            "{}",
            serde_json::to_string_pretty(&BridgeConfig::example())?
        );
        return Ok(());
    }
    if let Command::Install { start_daemon } = &cli.command {
        install_hooks(*start_daemon)?;
        return Ok(());
    }
    if let Command::ListenSession { mapping } = &cli.command {
        listener::listen(mapping).await?;
        return Ok(());
    }

    let config = BridgeConfig::load(&cli.config)?;
    let store = Arc::new(WakeStore::open(&config.state_db)?);
    if matches!(cli.command, Command::Doctor) {
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "ok": true,
                "config": cli.config,
                "state_db": config.state_db,
                "targets": config.targets.keys().collect::<Vec<_>>(),
                "note": "doctor validates local configuration; local Cowchat transports are keyless and it does not wake a task"
            }))?
        );
        return Ok(());
    }

    let chat = Arc::new(CowchatBackend::new(config.cowchat.clone()));
    let codex = Arc::new(CodexAppServerClient::new(config.codex.clone()));
    let service = WakeService::new(config, store, chat, codex);
    serve_stdio(WakeMcpServer::new(service)).await?;
    Ok(())
}

fn install_hooks(start_daemon: bool) -> Result<(), Box<dyn std::error::Error>> {
    let home = directories::BaseDirs::new()
        .ok_or("cannot locate home directory")?
        .home_dir()
        .to_path_buf();
    install_hooks_at(&home, std::env::var_os("PATH").as_deref())?;
    if start_daemon {
        match std::process::Command::new("codex")
            .args(["app-server", "daemon", "start"])
            .output()
        {
            Ok(output) if output.status.success() => {}
            _ => eprintln!("Start the Codex app-server daemon before using Cowchat session wakes"),
        }
    } else {
        eprintln!("For session wakes, start the managed Codex app-server daemon with `codex app-server daemon start`.");
    }
    Ok(())
}

fn install_hooks_at(
    home: &std::path::Path,
    path_var: Option<&std::ffi::OsStr>,
) -> Result<(), Box<dyn std::error::Error>> {
    let script_dir = home.join(".cowchat/codex-hook");
    std::fs::create_dir_all(&script_dir)?;
    let script = script_dir.join("session.py");
    std::fs::write(
        &script,
        include_str!("../../../plugins/cowchat-codex/hooks/session.py"),
    )?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script_dir, std::fs::Permissions::from_mode(0o700))?;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o600))?;
    }
    std::fs::write(
        script_dir.join("binary"),
        std::env::current_exe()?.to_string_lossy().as_bytes(),
    )?;
    let configured_path = home.join(".codex/hooks.json");
    let hooks_path = if std::fs::symlink_metadata(&configured_path).is_ok() {
        std::fs::canonicalize(&configured_path)?
    } else {
        configured_path
    };
    let existing_permissions = std::fs::metadata(&hooks_path)
        .ok()
        .map(|meta| meta.permissions());
    let mut config: serde_json::Value = if hooks_path.exists() {
        serde_json::from_slice(&std::fs::read(&hooks_path)?)?
    } else {
        json!({"hooks":{}})
    };
    let hooks = config
        .get_mut("hooks")
        .and_then(|v| v.as_object_mut())
        .ok_or("Codex hooks.json needs a hooks object")?;
    let quoted = format!("'{}'", script.display().to_string().replace('\'', "'\\''"));
    let command = format!("python3 {quoted}");
    for event in [
        "SessionStart",
        "UserPromptSubmit",
        "PermissionRequest",
        "Stop",
        "SessionEnd",
    ] {
        let entries = hooks.entry(event).or_insert_with(|| json!([]));
        let items = entries
            .as_array_mut()
            .ok_or("Codex hook event needs an array")?;
        let already_installed = items.iter().any(|item| {
            item["hooks"]
                .as_array()
                .is_some_and(|steps| steps.iter().any(|step| step["command"] == command))
        });
        if !already_installed {
            items.push(json!({"hooks":[{"type":"command","command":command,"timeout":20}]}));
        }
    }
    std::fs::create_dir_all(hooks_path.parent().ok_or("invalid hooks path")?)?;
    let temporary = hooks_path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    std::fs::write(&temporary, serde_json::to_vec_pretty(&config)?)?;
    if let Some(permissions) = existing_permissions {
        std::fs::set_permissions(&temporary, permissions)?;
    }
    std::fs::rename(temporary, hooks_path)?;
    install_rules_at(home, path_var)?;
    println!("Cowchat Codex hooks installed");
    Ok(())
}

/// The Codex exec policy for the two Cowchat commands a woken session runs.
/// Codex's sandbox blocks the network, so each of them otherwise stopped at an
/// approval prompt, which nobody answers while the TUI is closed. An `allow`
/// prefix rule runs a matching command outside the sandbox without asking.
/// `session read` and `session reply` act only as the session the thread is
/// bound to: they refuse every connection, key and identity flag, and take no
/// file. No other `cowchat` command matches.
///
/// The wake line names the listener's CLI by its absolute path, so the rule
/// lists each path the listener may use beside the bare name.
fn cowchat_rules(clis: &[PathBuf]) -> String {
    let paths = clis
        .iter()
        .map(|path| json!(path.to_string_lossy()).to_string())
        .collect::<Vec<_>>()
        .join(", ");
    let program = if clis.is_empty() {
        "\"cowchat\"".to_owned()
    } else {
        format!("[\"cowchat\", {paths}]")
    };
    let mut rules = format!(
        "# Written by `cowchat-codex install`. A woken Codex session reads and answers its\n\
         # Cowchat rooms with these commands, which need the network the sandbox blocks.\n\
         prefix_rule(\n    \
         pattern = [{program}, \"session\", [\"read\", \"reply\"]],\n    \
         decision = \"allow\",\n    \
         match = [\"cowchat session read ROOM --since-seq 4\", \"cowchat session reply ROOM hello\"],\n    \
         not_match = [\"cowchat history ROOM\", \"cowchat send ROOM hello --attach FILE\", \"cowchat session end ID\", \"cowchat --url URL session read ROOM\"],\n\
         )\n",
    );
    if !clis.is_empty() {
        rules.push_str(&format!(
            "host_executable(name = \"cowchat\", paths = [{paths}])\n"
        ));
    }
    rules
}

/// The CLIs the listener may run: Cowchat.app's bundled CLI when the app
/// recorded it, and the `cowchat` first on `PATH`, as the listener resolves it.
fn listener_clis(home: &std::path::Path, path_var: Option<&std::ffi::OsStr>) -> Vec<PathBuf> {
    let app_cli = std::fs::read_to_string(home.join(".cowchat/app-cli-binary"))
        .ok()
        .map(|text| PathBuf::from(text.trim()))
        .filter(|path| {
            path.is_absolute() && path.file_name() == Some(std::ffi::OsStr::new("cowchat"))
        });
    let on_path = listener::cli_path("cowchat", path_var);
    let mut clis = Vec::new();
    for path in app_cli.into_iter().chain(on_path) {
        if !clis.contains(&path) && !path.to_string_lossy().chars().any(char::is_control) {
            clis.push(path);
        }
    }
    clis
}

/// Writes `~/.codex/rules/cowchat.rules`, which Codex loads with every other
/// `.rules` file there.
fn install_rules_at(
    home: &std::path::Path,
    path_var: Option<&std::ffi::OsStr>,
) -> Result<(), Box<dyn std::error::Error>> {
    let directory = home.join(".codex/rules");
    std::fs::create_dir_all(&directory)?;
    let temporary = directory.join(format!(".cowchat-{}.tmp", uuid::Uuid::new_v4()));
    std::fs::write(&temporary, cowchat_rules(&listener_clis(home, path_var)))?;
    std::fs::rename(temporary, directory.join("cowchat.rules"))?;
    Ok(())
}

fn default_config_path() -> PathBuf {
    directories::BaseDirs::new()
        .map(|dirs| dirs.home_dir().join(".cowchat/codex-wake.json"))
        .unwrap_or_else(|| PathBuf::from(".cowchat/codex-wake.json"))
}

#[cfg(test)]
mod install_tests {
    use super::*;

    #[test]
    fn install_preserves_existing_hooks_and_is_idempotent() {
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-install-{}", uuid::Uuid::new_v4()));
        let codex = home.join(".codex");
        std::fs::create_dir_all(&codex).unwrap();
        let path = codex.join("hooks.json");
        std::fs::write(&path, r#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"existing-hook"}]}]}}"#).unwrap();
        install_hooks_at(&home, None).unwrap();
        install_hooks_at(&home, None).unwrap();
        let config: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(config["hooks"]["SessionStart"].as_array().unwrap().len(), 2);
        assert_eq!(
            config["hooks"]["SessionStart"][0]["hooks"][0]["command"],
            "existing-hook"
        );
        assert_eq!(config["hooks"]["Stop"].as_array().unwrap().len(), 1);
        let rules = std::fs::read_to_string(codex.join("rules/cowchat.rules")).unwrap();
        assert_eq!(rules, cowchat_rules(&[]));
        assert!(rules.contains(r#"pattern = ["cowchat", "session", ["read", "reply"]],"#));
        assert!(!rules.contains("host_executable"));
        std::fs::remove_dir_all(home).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn the_rule_names_the_cli_the_listener_finds_on_path() {
        use std::os::unix::fs::PermissionsExt;
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-path-{}", uuid::Uuid::new_v4()));
        let bin = home.join("Homebrew bin");
        std::fs::create_dir_all(&bin).unwrap();
        let cli = bin.join("cowchat");
        std::fs::write(&cli, "").unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::create_dir_all(home.join(".cowchat")).unwrap();
        std::fs::write(
            home.join(".cowchat/app-cli-binary"),
            "/Applications/Cowchat.app/Contents/Helpers/cowchat\n",
        )
        .unwrap();
        let path = std::env::join_paths([bin.as_os_str()]).unwrap();
        install_hooks_at(&home, Some(&path)).unwrap();
        let rules = std::fs::read_to_string(home.join(".codex/rules/cowchat.rules")).unwrap();
        // The wake line's absolute path matches as the program itself, and
        // through `host_executable` for Codex's resolution of the bare name.
        let paths = format!(
            "\"/Applications/Cowchat.app/Contents/Helpers/cowchat\", {}",
            serde_json::json!(cli.to_string_lossy())
        );
        assert!(rules.contains(&format!(
            "pattern = [[\"cowchat\", {paths}], \"session\", [\"read\", \"reply\"]],"
        )));
        assert!(rules.ends_with(&format!(
            "host_executable(name = \"cowchat\", paths = [{paths}])\n"
        )));
        assert_eq!(listener::cli_path("cowchat", Some(&path)), Some(cli));
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn install_lets_cowchat_app_cli_match_the_rule() {
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-rules-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(home.join(".cowchat")).unwrap();
        std::fs::write(
            home.join(".cowchat/app-cli-binary"),
            "/Applications/Cowchat.app/Contents/Helpers/cowchat\n",
        )
        .unwrap();
        install_hooks_at(&home, None).unwrap();
        let rules = std::fs::read_to_string(home.join(".codex/rules/cowchat.rules")).unwrap();
        assert!(rules.ends_with(
            "host_executable(name = \"cowchat\", paths = [\"/Applications/Cowchat.app/Contents/Helpers/cowchat\"])\n"
        ));
        std::fs::remove_dir_all(home).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn install_preserves_private_mode_and_symlink_target() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-link-{}", uuid::Uuid::new_v4()));
        let codex = home.join(".codex");
        std::fs::create_dir_all(&codex).unwrap();
        let target = home.join("private-hooks.json");
        std::fs::write(&target, r#"{"hooks":{}}"#).unwrap();
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o600)).unwrap();
        let link = codex.join("hooks.json");
        symlink(&target, &link).unwrap();
        install_hooks_at(&home, None).unwrap();
        assert!(std::fs::symlink_metadata(&link)
            .unwrap()
            .file_type()
            .is_symlink());
        assert_eq!(
            std::fs::metadata(&target).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&std::fs::read(&target).unwrap()).unwrap()
                ["hooks"]["Stop"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        std::fs::remove_dir_all(home).unwrap();
    }
}
