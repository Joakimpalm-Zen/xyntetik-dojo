//! Dojo's control plane for managed Runners: one supervisor for each user, the Runners it starts on this
//! machine, and the servers it only watches.
#![forbid(unsafe_code)]

pub mod cli;
pub mod client;
pub mod contract;
pub mod fit;
pub mod http;
pub mod hub;
pub mod limits;
pub mod local;
pub mod logs;
mod previous;
pub mod probe;
pub mod process;
pub mod profile;
pub mod profiles;
pub mod pull;
pub mod releases;
pub mod roles;
pub mod server;
pub mod setup;
pub mod supervisor;
pub mod telemetry;
