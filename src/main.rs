mod catalog;
mod db;
mod mcp;
mod policy;
mod profiler;
mod service;
mod store;
fn main() -> anyhow::Result<()> {
    service::run()
}
