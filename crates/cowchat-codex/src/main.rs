use clap::{Parser, Subcommand};
use cowchat_codex::app_server::{AppServerError, CodexAppServerClient};
use cowchat_codex::config::{self, BridgeConfig, CodexConfig};
use cowchat_codex::mcp::{serve_stdio, WakeMcpServer};
use cowchat_codex::service::{CowchatBackend, WakeService};
use cowchat_codex::store::WakeStore;
use cowchat_codex::trust::{self, InstalledHooks};
use serde_json::json;
use std::path::{Path, PathBuf};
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
    /// Trust Cowchat's hooks in Codex through the managed app-server, then check Codex lists all five trusted.
    Trust {
        /// Only report whether Codex lists every Cowchat hook trusted and on: exit 0 when it does, 1 when it
        /// doesn't, 2 when nothing answers at Codex's app-server socket, and 3 when it answers with an error.
        #[arg(long)]
        check: bool,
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
    if let Command::Trust { check } = &cli.command {
        std::process::exit(trust_hooks(*check).await);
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

struct HookHomes {
    user: PathBuf,
    cowchat: PathBuf,
    codex: PathBuf,
}

fn hook_homes() -> Result<HookHomes, &'static str> {
    let user = directories::BaseDirs::new()
        .ok_or("Couldn't find your home folder. Set HOME and try again.")?
        .home_dir()
        .to_path_buf();
    let cowchat = std::env::var_os("COWCHAT_HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| user.join(".cowchat"));
    // Codex runs the installed command from the session's working directory.
    if !cowchat.is_absolute() {
        return Err("COWCHAT_HOME must be an absolute path.");
    }
    let codex = config::codex_home(&user, std::env::var_os("CODEX_HOME").as_deref());
    Ok(HookHomes {
        user,
        cowchat,
        codex,
    })
}

/// `cowchat-codex trust`, returning the exit status: 0 when Codex trusts all five of Cowchat's hooks, and 1 when it
/// doesn't or trusting them failed. `--check` returns `trust::check_status`.
async fn trust_hooks(check: bool) -> i32 {
    let homes = match hook_homes() {
        Ok(homes) => homes,
        Err(error) => {
            eprintln!("{error}");
            // Not Codex's answer, so a check mustn't say the hooks aren't trusted.
            return if check { 3 } else { 1 };
        }
    };
    let installed = InstalledHooks::new(&homes.cowchat, &homes.codex);
    let mut codex = CodexConfig::default();
    codex.app_server_endpoint = codex
        .app_server_endpoint
        .replace("~/", &format!("{}/", homes.user.display()));
    // A check runs each time the app shows the agents, so a daemon that doesn't answer is given up on sooner.
    codex.request_timeout_seconds = if check { 5 } else { 15 };
    let client = CodexAppServerClient::new(codex);
    if check {
        let checked = trust::check_codex(&client, &installed, &homes.user).await;
        let status = trust::check_status(&checked);
        match checked {
            Ok(Ok(())) => println!("{}", json!({"trusted": true})),
            Ok(Err(reason)) => println!(
                "{}",
                json!({"trusted": false, "reason": reason.to_string()})
            ),
            Err(error) => eprintln!("{}", check_failure(&error)),
        }
        return status;
    }
    // Codex's daemon may still be opening its socket just after `codex app-server daemon start`.
    let mut attempts = 0;
    let record = trust::record_path(&homes.cowchat);
    let result = loop {
        let result = trust::trust(&client, &installed, &homes.user, &record).await;
        match &result {
            Err(trust::TrustError::AppServer(AppServerError::UnixConnect(_))) if attempts < 20 => {
                attempts += 1;
                tokio::time::sleep(std::time::Duration::from_millis(250)).await;
            }
            _ => break result,
        }
    };
    match result {
        Ok(trusted) => {
            println!("{}", json!({"trusted": trusted}));
            0
        }
        Err(error) => {
            eprintln!("{error}");
            1
        }
    }
}

/// What `trust --check` writes when Codex's app-server didn't answer whether it trusts the hooks: what happened, then
/// one thing to do. A daemon that accepted the connection and stalled needs a restart; one that nothing answers for
/// needs starting. Nothing answering at the socket says so itself, so it isn't put inside another sentence that does.
fn check_failure(error: &AppServerError) -> String {
    match error {
        AppServerError::ConnectTimeout(_) => format!("{error}. Restart Codex and try again."),
        AppServerError::UnixConnect(_) => {
            format!("{error}. Start it with `codex app-server daemon start` and try again.")
        }
        error if error.is_unreachable() => format!(
            "Can't reach Codex's app-server ({error}). Start it with `codex app-server daemon start` and try again."
        ),
        error => format!(
            "Couldn't check hook trust with Codex's app-server ({error}). Restart Codex and try again."
        ),
    }
}

fn install_hooks(start_daemon: bool) -> Result<(), Box<dyn std::error::Error>> {
    let homes = hook_homes()?;
    let homebrew = listener::HOMEBREW_PREFIXES.map(Path::new);
    install_hooks_at(&homes, &homebrew)?;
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
    homes: &HookHomes,
    homebrew_prefixes: &[&Path],
) -> Result<(), Box<dyn std::error::Error>> {
    let script = trust::hook_script_path(&homes.cowchat);
    let script_dir = script.parent().ok_or("invalid hook script path")?;
    std::fs::create_dir_all(script_dir)?;
    std::fs::write(&script, trust::HOOK_SCRIPT)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(script_dir, std::fs::Permissions::from_mode(0o700))?;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o600))?;
    }
    std::fs::write(
        script_dir.join("binary"),
        std::env::current_exe()?.to_string_lossy().as_bytes(),
    )?;
    let configured_path = homes.codex.join("hooks.json");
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
    trust::add_install_groups(&mut config, &trust::hook_command(&homes.cowchat))?;
    std::fs::create_dir_all(hooks_path.parent().ok_or("invalid hooks path")?)?;
    let temporary = hooks_path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    std::fs::write(&temporary, serde_json::to_vec_pretty(&config)?)?;
    if let Some(permissions) = existing_permissions {
        std::fs::set_permissions(&temporary, permissions)?;
    }
    std::fs::rename(temporary, hooks_path)?;
    install_rules_at(homes, homebrew_prefixes)?;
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
/// Codex matches the program as the literal word, so the rule names only the
/// trusted CLIs' absolute paths, which the wake line uses. A rule for bare
/// `cowchat` would let any `cowchat` first on `PATH` run outside the sandbox.
fn cowchat_rules(clis: &[PathBuf]) -> String {
    let mut rules = String::from(
        "# Written by `cowchat-codex install`. A woken Codex session reads and answers its\n\
         # Cowchat rooms with these commands, which need the network the sandbox blocks.\n",
    );
    if clis.is_empty() {
        rules.push_str(
            "# No Cowchat.app or Homebrew `cowchat` was found, so no command runs without approval.\n",
        );
        return rules;
    }
    let paths = clis
        .iter()
        .map(|path| json!(path.to_string_lossy()).to_string())
        .collect::<Vec<_>>()
        .join(", ");
    // Codex parses the examples as shell words when it loads the file, so
    // only a path a shell leaves alone can serve as an example.
    let examples = clis
        .iter()
        .map(|path| path.to_string_lossy())
        .find(|path| {
            path.chars()
                .all(|c| c.is_ascii_alphanumeric() || "/._-+@%:,=".contains(c))
        })
        .map(|example| {
            let example = |rest: &str| json!(format!("{example} {rest}")).to_string();
            format!(
                "    match = [{}, {}],\n    not_match = [\"cowchat session read ROOM\", {}, {}, {}],\n",
                example("session read ROOM --since-seq 4"),
                example("session reply ROOM hello"),
                example("history ROOM"),
                example("send ROOM hello --attach FILE"),
                example("session end ID"),
            )
        })
        .unwrap_or_else(|| "    not_match = [\"cowchat session read ROOM\"],\n".to_owned());
    rules.push_str(&format!(
        "prefix_rule(\n    \
         pattern = [[{paths}], \"session\", [\"read\", \"reply\"]],\n    \
         decision = \"allow\",\n\
         {examples}\
         )\n",
    ));
    rules
}

/// The path Cowchat.app recorded for its bundled CLI, read only from a
/// private file the user owns, not a link, as the Codex hook reads it.
fn app_record(homes: &HookHomes) -> Option<PathBuf> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let record = homes.cowchat.join("app-cli-binary");
    let meta = std::fs::symlink_metadata(&record).ok()?;
    let owner = std::fs::metadata(&homes.user).ok()?.uid();
    let private =
        meta.file_type().is_file() && meta.uid() == owner && meta.permissions().mode() & 0o077 == 0;
    private
        .then(|| std::fs::read_to_string(&record).ok())
        .flatten()
        .map(|text| PathBuf::from(text.trim()))
}

/// Writes `rules/cowchat.rules` in the Codex home, which Codex loads with
/// every other `.rules` file there.
fn install_rules_at(
    homes: &HookHomes,
    homebrew_prefixes: &[&Path],
) -> Result<(), Box<dyn std::error::Error>> {
    let clis = listener::trusted_clis(
        app_record(homes).as_deref(),
        Some(&homes.user),
        homebrew_prefixes,
    );
    let directory = homes.codex.join("rules");
    std::fs::create_dir_all(&directory)?;
    let temporary = directory.join(format!(".cowchat-{}.tmp", uuid::Uuid::new_v4()));
    std::fs::write(&temporary, cowchat_rules(&clis))?;
    std::fs::rename(temporary, directory.join("cowchat.rules"))?;
    Ok(())
}

fn default_config_path() -> PathBuf {
    directories::BaseDirs::new()
        .map(|dirs| dirs.home_dir().join(".cowchat/codex-wake.json"))
        .unwrap_or_else(|| PathBuf::from(".cowchat/codex-wake.json"))
}

#[cfg(test)]
mod check_failure_tests {
    use super::*;

    /// Each line says what happened and then one thing to do, each sentence ending in one full stop.
    #[test]
    fn each_check_failure_is_two_sentences_with_one_next_step() {
        let lines = [
            (
                check_failure(&AppServerError::ConnectTimeout(5)),
                "Codex app-server didn't respond within 5 seconds. Restart Codex and try again.",
            ),
            (
                check_failure(&AppServerError::UnixConnect(
                    std::io::Error::from_raw_os_error(2),
                )),
                "Codex app-server isn't answering. Start it with `codex app-server daemon start` and try again.",
            ),
            (
                check_failure(&AppServerError::Timeout("hooks/list".into())),
                "Couldn't check hook trust with Codex's app-server (Codex app-server request hooks/list timed \
                 out). Restart Codex and try again.",
            ),
        ];
        for (line, expected) in lines {
            assert_eq!(line, expected);
            assert!(!line.contains(".."), "{line}");
            assert_eq!(line.matches(". ").count(), 1, "two sentences: {line}");
            assert!(line.ends_with(" and try again."), "{line}");
            assert_eq!(
                line.matches("try again").count(),
                1,
                "one next step: {line}"
            );
        }
    }
}

#[cfg(test)]
mod install_tests {
    use super::*;

    fn homes(user: &Path) -> HookHomes {
        HookHomes {
            user: user.to_path_buf(),
            cowchat: user.join(".cowchat"),
            codex: user.join(".codex"),
        }
    }

    #[test]
    fn install_preserves_existing_hooks_and_is_idempotent() {
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-install-{}", uuid::Uuid::new_v4()));
        let codex = home.join(".codex");
        std::fs::create_dir_all(&codex).unwrap();
        let path = codex.join("hooks.json");
        std::fs::write(&path, r#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"existing-hook"}]}]}}"#).unwrap();
        install_hooks_at(&homes(&home), &[]).unwrap();
        install_hooks_at(&homes(&home), &[]).unwrap();
        let config: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(config["hooks"]["SessionStart"].as_array().unwrap().len(), 2);
        assert_eq!(
            config["hooks"]["SessionStart"][0]["hooks"][0]["command"],
            "existing-hook"
        );
        assert_eq!(config["hooks"]["Stop"].as_array().unwrap().len(), 1);
        // With no trusted CLI, nothing runs without approval.
        let rules = std::fs::read_to_string(codex.join("rules/cowchat.rules")).unwrap();
        assert_eq!(rules, cowchat_rules(&[]));
        assert!(!rules.contains("prefix_rule"));
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn install_writes_into_codex_home_where_trust_looks_for_its_hooks() {
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-home-{}", uuid::Uuid::new_v4()));
        let codex_home = home.join("elsewhere/codex");
        let mut homes = homes(&home);
        homes.codex = codex_home.clone();
        install_hooks_at(&homes, &[]).unwrap();
        assert!(!home.join(".codex").exists(), "nothing goes to ~/.codex");
        assert!(codex_home.join("rules/cowchat.rules").exists());
        let written: serde_json::Value =
            serde_json::from_slice(&std::fs::read(codex_home.join("hooks.json")).unwrap()).unwrap();
        // List the file as Codex 0.174 does, and trust finds install's five hooks in it.
        let installed = InstalledHooks::new(&homes.cowchat, &codex_home);
        let source = codex_home.join("hooks.json").display().to_string();
        let mut hooks = Vec::new();
        for event in trust::EVENTS {
            let step = &written["hooks"][event.config_name][0]["hooks"][0];
            let timeout = step["timeout"].as_u64().unwrap();
            hooks.push(json!({
                "key": format!("{source}:{}:0:0", event.listed_name),
                "eventName": event.listed_name,
                "handlerType": step["type"],
                "command": step["command"],
                "timeoutSec": event.timeout_cap.map_or(timeout, |cap| cap.min(timeout)),
                "sourcePath": source,
                "enabled": true,
                "currentHash": "sha256:0",
                "trustStatus": "untrusted",
            }));
        }
        let entries = installed.entries(&json!({"data": [{"hooks": hooks}]}));
        assert_eq!(entries.len(), 5);
        installed
            .verify_files()
            .expect("trust accepts what install wrote");
        std::fs::remove_dir_all(home).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn the_rule_names_only_trusted_clis_by_their_absolute_paths() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-trust-{}", uuid::Uuid::new_v4()));
        // Homebrew's link into its Cellar.
        let brew = home.join("brew");
        let cellar = brew.join("Cellar/cowchat/0.9.17/bin/cowchat");
        std::fs::create_dir_all(cellar.parent().unwrap()).unwrap();
        std::fs::write(&cellar, "").unwrap();
        std::fs::set_permissions(&cellar, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::create_dir_all(brew.join("bin")).unwrap();
        symlink(&cellar, brew.join("bin/cowchat")).unwrap();
        // An app record for a build in a temporary project folder.
        std::fs::create_dir_all(home.join(".cowchat")).unwrap();
        let build = home.join("code/Cowchat.app/Contents/Helpers/cowchat");
        std::fs::create_dir_all(build.parent().unwrap()).unwrap();
        std::fs::write(&build, "").unwrap();
        std::fs::set_permissions(&build, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(
            home.join(".cowchat/app-cli-binary"),
            build.to_string_lossy().as_bytes(),
        )
        .unwrap();
        install_hooks_at(&homes(&home), &[brew.as_path()]).unwrap();
        let rules = std::fs::read_to_string(home.join(".codex/rules/cowchat.rules")).unwrap();
        let linked = serde_json::json!(brew.join("bin/cowchat").to_string_lossy()).to_string();
        assert!(
            rules.contains(&format!(
                "pattern = [[{linked}], \"session\", [\"read\", \"reply\"]],"
            )),
            "{rules}"
        );
        // No bare `cowchat`, which Codex matches against whatever is first on PATH.
        assert!(!rules.contains("[\"cowchat\""), "{rules}");
        assert!(!rules.contains("host_executable"));
        assert!(!rules.contains("code/Cowchat.app"));
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn the_rule_lists_each_trusted_path_as_the_program() {
        let app = PathBuf::from("/Applications/Cowchat.app/Contents/Helpers/cowchat");
        let brew = PathBuf::from("/opt/homebrew/bin/cowchat");
        let rules = cowchat_rules(&[app, brew]);
        assert!(rules.contains(
            "pattern = [[\"/Applications/Cowchat.app/Contents/Helpers/cowchat\", \"/opt/homebrew/bin/cowchat\"], \"session\", [\"read\", \"reply\"]],"
        ));
        assert!(rules.contains(
            "match = [\"/Applications/Cowchat.app/Contents/Helpers/cowchat session read ROOM --since-seq 4\""
        ));
        // An app in a folder whose path a shell would split or unquote can't
        // be an example, which Codex parses as shell words.
        for odd in [
            "/Applications/My Apps/Cowchat.app/Contents/Helpers/cowchat",
            "/Applications/Bob's.app/Contents/Helpers/cowchat",
            "/Applications/Say\"hi\".app/Contents/Helpers/cowchat",
            "/Applications/Back\\slash.app/Contents/Helpers/cowchat",
        ] {
            let rules = cowchat_rules(&[PathBuf::from(odd)]);
            assert!(rules.contains("pattern = [["), "{rules}");
            assert!(!rules.contains("    match = ["), "{odd}: {rules}");
            assert!(rules.contains("not_match = [\"cowchat session read ROOM\"]"));
        }
    }

    #[cfg(unix)]
    #[test]
    fn the_app_record_is_read_only_from_a_private_file() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let home =
            std::env::temp_dir().join(format!("cowchat-codex-record-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(home.join(".cowchat")).unwrap();
        let record = home.join(".cowchat/app-cli-binary");
        std::fs::write(
            &record,
            "/Applications/Cowchat.app/Contents/Helpers/cowchat\n",
        )
        .unwrap();
        std::fs::set_permissions(&record, std::fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(
            app_record(&homes(&home)),
            Some(PathBuf::from(
                "/Applications/Cowchat.app/Contents/Helpers/cowchat"
            ))
        );
        std::fs::set_permissions(&record, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(app_record(&homes(&home)), None);
        let elsewhere = home.join("elsewhere");
        std::fs::rename(&record, &elsewhere).unwrap();
        std::fs::set_permissions(&elsewhere, std::fs::Permissions::from_mode(0o600)).unwrap();
        symlink(&elsewhere, &record).unwrap();
        assert_eq!(app_record(&homes(&home)), None);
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
        install_hooks_at(&homes(&home), &[]).unwrap();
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
