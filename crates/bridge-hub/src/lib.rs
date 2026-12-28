pub const HUB_VERSION: &str = match option_env!("ROAM_RELEASE_VERSION") {
    Some(tag) => tag,
    None => "dev",
};

pub mod adapter_bus;
pub mod antigravity_adapter;
pub mod auth;
pub mod codex_adapter;
pub mod connections;
mod conversation_alerts;
mod agy;
mod cli;
mod local_cli;
pub mod e2ee;
mod files;
pub mod launcher;
pub mod network;
pub mod pairing;
pub mod rendezvous;
pub mod server;
pub mod tunnel;
pub mod voice;

pub use server::{start_hub, HubConfig, RunningHub};
