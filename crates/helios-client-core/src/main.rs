use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::Result;
use clap::{Parser, Subcommand};
use helios_client_core::{ClientSession, ClientSessionConfig};
use helios_proto::{DeviceId, DeviceIdentity, QualityMode};
use tracing_subscriber::EnvFilter;

#[derive(Debug, Parser)]
#[command(
    name = "helios-cli",
    about = "Helios Client Diagnostic CLI (pair, list hosts, verify QUIC P2P/Relay stream)"
)]
struct Cli {
    /// Path to persisted Ed25519 client identity JSON.
    #[arg(long, env = "HELIOS_IDENTITY_PATH", default_value = "client-identity.json")]
    identity: PathBuf,

    /// Friendly display name for this macOS/Client machine.
    #[arg(long, env = "HELIOS_CLIENT_NAME", default_value = "MacBook")]
    name: String,

    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Print (or initialize) this Client's Helios Device ID and Ed25519 public key.
    Identity,

    /// List all online Windows Hosts registered on the DigitalOcean relay.
    ListHosts {
        #[arg(long, env = "HELIOS_RELAY_URL", default_value = "wss://137-184-27-200.sslip.io/ws")]
        relay: String,

        #[arg(long, env = "HELIOS_PAIRING_TOKEN")]
        pairing_token: Option<String>,
    },

    /// Connect to an online lab computer over QUIC and print live FPS, kbps, and RTT stats.
    Connect {
        #[arg(long, env = "HELIOS_RELAY_URL", default_value = "wss://137-184-27-200.sslip.io/ws")]
        relay: String,

        /// Optional target computer name or Device ID (if omitted, connects to the first online computer).
        #[arg(long, alias = "host")]
        host_id: Option<String>,

        #[arg(long, env = "HELIOS_PAIRING_TOKEN")]
        pairing_token: Option<String>,

        /// Initial quality mode: auto | survival | low | balanced | smooth
        #[arg(long, default_value = "auto")]
        mode: String,

        /// Force DigitalOcean UDP relay fallback instead of direct P2P (for testing).
        #[arg(long, default_value_t = false)]
        force_relay: bool,
    },
}

fn parse_mode(s: &str) -> QualityMode {
    match s.to_ascii_lowercase().as_str() {
        "survival" | "text" => QualityMode::SurvivalText,
        "low" | "slow" => QualityMode::LowBandwidth,
        "balanced" => QualityMode::Balanced,
        "smooth" => QualityMode::Smooth,
        _ => QualityMode::Auto,
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();

    let cli = Cli::parse();
    let identity = DeviceIdentity::load_or_create(&cli.identity, &cli.name)?;

    match cli.command {
        Command::Identity => {
            println!("Client Name: {}", identity.name);
            println!("Device ID  : {}", identity.device_id);
            println!("Public Key : {}", identity.public_key_b64());
        }

        Command::ListHosts {
            relay,
            pairing_token,
        } => {
            let cfg = ClientSessionConfig {
                relay_url: relay,
                identity,
                pairing_token,
                access_token: None,
                initial_mode: QualityMode::Auto,
                force_relay: false,
            };
            let hosts = ClientSession::list_online_hosts(&cfg).await?;
            if hosts.is_empty() {
                println!("No online computers currently connected to relay.");
            } else {
                for h in hosts {
                    println!(
                        "{:<18} | {:<8} | active_sessions={} | {}",
                        h.name, h.os, h.active_sessions, h.device_id
                    );
                }
            }
        }

        Command::Connect {
            relay,
            host_id,
            pairing_token,
            mode,
            force_relay,
        } => {
            let cfg = ClientSessionConfig {
                relay_url: relay,
                identity,
                pairing_token,
                access_token: None,
                initial_mode: parse_mode(&mode),
                force_relay,
            };

            let target_id = match host_id {
                Some(query) if query.starts_with("HL-") => DeviceId(query),
                Some(query) => {
                    let hosts = ClientSession::list_online_hosts(&cfg).await?;
                    hosts
                        .into_iter()
                        .find(|h| h.name.eq_ignore_ascii_case(&query))
                        .map(|h| h.device_id)
                        .ok_or_else(|| anyhow::anyhow!("No online computer named '{query}' found"))?
                }
                None => {
                    let hosts = ClientSession::list_online_hosts(&cfg).await?;
                    let first = hosts
                        .into_iter()
                        .next()
                        .ok_or_else(|| anyhow::anyhow!("No online computers available on relay"))?;
                    println!("Connecting to {}...", first.name);
                    first.device_id
                }
            };

            let frames = Arc::new(AtomicU64::new(0));
            let frames_cb = frames.clone();

            let (_session, handle) = ClientSession::connect_and_stream(
                cfg,
                target_id,
                Box::new(move |w, h, _rgba, stats| {
                    let count = frames_cb.fetch_add(1, Ordering::Relaxed) + 1;
                    if count == 1 || count.is_multiple_of(15) {
                        let path = if stats.using_relay { "RELAY" } else { "P2P" };
                        println!(
                            "[frame #{count} {path}] {w}x{h} | RTT={:.1}ms | {:.1} FPS | {} kbps",
                            stats.rtt_ms, stats.fps, stats.video_kbps
                        );
                    }
                }),
            )
            .await?;

            handle.await??;
        }
    }

    Ok(())
}
