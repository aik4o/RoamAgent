#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    agent_bridge_tauri_lib::run()
}
