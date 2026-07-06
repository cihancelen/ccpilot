//! Command-line configuration.

use clap::Parser;
use std::time::Duration;

/// ccpilot — monitor local Claude Code sessions and answer permission prompts
/// from an external UI.
#[derive(Debug, Clone, Parser)]
#[command(name = "ccpilot", version, about)]
pub struct Config {
    /// TCP port to listen on. The daemon always binds to 127.0.0.1 only.
    #[arg(long, env = "CCPILOT_PORT", default_value_t = 4517)]
    pub port: u16,

    /// How long (seconds) to hold a permission-request hook open waiting for a
    /// UI decision before falling back to the terminal prompt. Tune this to
    /// taste: lower = a stray prompt falls back to the terminal sooner; higher =
    /// more time to answer from the UI.
    #[arg(long, env = "CCPILOT_DECISION_TIMEOUT", default_value_t = 50)]
    pub decision_timeout: u64,

    /// Drop sessions that have had no hook events for this many hours.
    #[arg(long, env = "CCPILOT_STALE_AFTER_HOURS", default_value_t = 24)]
    pub stale_after_hours: u64,

    /// Optional shared secret. When set, every request except the debug page
    /// (`GET /`) must present it as `Authorization: Bearer <token>` (or, for the
    /// WebSocket, a `?token=<token>` query param). Also read from the
    /// `CCPILOT_TOKEN` environment variable. Unset ⇒ no authentication.
    #[arg(long, env = "CCPILOT_TOKEN", hide_env_values = true)]
    pub token: Option<String>,
}

impl Config {
    pub fn decision_timeout(&self) -> Duration {
        Duration::from_secs(self.decision_timeout)
    }

    pub fn stale_after(&self) -> chrono::Duration {
        chrono::Duration::hours(self.stale_after_hours as i64)
    }
}
