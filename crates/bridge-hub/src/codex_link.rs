//! Process-local Codex Desktop CLI override. The original CLI still owns the runtime.
use std::env;
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use bridge_hub::codex_adapter::link;
use futures_util::{SinkExt, StreamExt};
use tokio::process::Command;
use tokio_tungstenite::tungstenite::Message;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn command(exe: &Path) -> Command {
    let mut child = Command::new(exe);
    child.env_remove("ROAM_CODEX_RUNTIME")
        .env_remove("CODEX_CLI_PATH")
        .env("CODEX_APP_RUNTIME_CLI_PATH", exe)
        .kill_on_drop(true);
    #[cfg(windows)]
    child.creation_flags(0x08000000);
    child
}

async fn relay(exe: &Path, socket: &Path) -> Result<()> {
    let mut proxy = command(exe)
        .args(["app-server", "proxy", "--sock"]).arg(socket)
        .stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let pipe = tokio::io::join(proxy.stdout.take().unwrap(), proxy.stdin.take().unwrap());
    // The HTTP upgrade travels over the CLI's local socket proxy, not a TCP listener.
    let (mut ws, _) = tokio_tungstenite::client_async("ws://localhost/rpc", pipe).await?;
    let (tx, mut input) = tokio::sync::mpsc::channel(32);
    // A blocked console read must not keep the relay alive after its socket closes.
    std::thread::spawn(move || {
        for line in io::stdin().lock().lines().map_while(std::result::Result::ok) {
            if tx.blocking_send(line).is_err() { break; }
        }
    });
    loop {
        tokio::select! {
            line = input.recv() => match line {
                Some(text) => ws.send(Message::Text(text.into())).await?,
                None => { let _ = ws.close(None).await; break; }
            },
            reply = ws.next() => match reply.transpose()? {
                Some(Message::Text(text)) => {
                    let mut out = io::stdout().lock();
                    writeln!(out, "{text}")?;
                    out.flush()?;
                }
                Some(Message::Ping(_)) => ws.flush().await?,
                Some(Message::Close(_)) | None => break,
                _ => {}
            }
        }
    }
    Ok(())
}

async fn desktop(exe: &Path, args: &[OsString]) -> Result<()> {
    let dir = link::directory().ok_or("missing user profile")?;
    let lock = OpenOptions::new().create(true).truncate(false).write(true).open(dir.join("owner"))?;
    lock.try_lock()?;
    let name = &uuid::Uuid::new_v4().simple().to_string()[..16];
    let socket = dir.join(name);
    if socket.to_string_lossy().len() > 106 {
        return Err("Codex link socket path is too long".into());
    }
    let mut server = command(exe)
        .args(args.iter().filter(|arg| *arg != "--stdio"))
        .arg("--listen").arg(format!("unix://{}", socket.display()))
        .stdin(Stdio::null()).stdout(Stdio::null()).spawn()?;
    let result = async {
        tokio::time::timeout(Duration::from_secs(15), async {
            while !socket.exists() {
                if server.try_wait()?.is_some() { return Err(io::Error::other("Codex exited")); }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Ok(())
        }).await??;
        fs::write(dir.join("active"), name)?;
        relay(exe, &socket).await
    }.await;
    let _ = server.kill().await;
    let _ = fs::remove_file(dir.join("active"));
    let _ = fs::remove_file(socket);
    result
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<()> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if args.first().is_some_and(|a| a == "--roam-client") {
        let socket = link::active_socket().ok_or("Codex link is offline")?;
        let exe = PathBuf::from(args.get(1).ok_or("missing Codex runtime")?);
        return relay(&exe, &socket).await;
    }
    let exe = PathBuf::from(env::var_os("ROAM_CODEX_RUNTIME").ok_or("use the linked launcher")?);
    if args.iter().any(|s| s == "app-server")
        && args.iter().any(|s| s == "--analytics-default-enabled" || s == "--stdio")
        && !args.iter().any(|s| s == "--listen" || s == "--print-startup-config")
    {
        return desktop(&exe, &args).await;
    }
    let status = command(&exe).args(&args).status().await?;
    std::process::exit(status.code().unwrap_or(1))
}
