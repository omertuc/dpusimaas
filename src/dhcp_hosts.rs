//! On a private LAN (deploy/private-lan.sh), dpusimaas's own dnsmasq is the DHCP server, and it
//! names each host-trusted lease's host: one file per lease in dnsmasq's --dhcp-hostsdir maps the
//! host's boot MAC to `sim-<lease id>`, the node name the host joins the cluster as. On the lab LAN
//! the lab's DHCP and DNS name the host, and there's no directory.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};

use crate::lease::Lease;

/// The hostname a host-trusted lease's host gets, which is also its node name.
pub fn host_name(lease: &Lease) -> String {
    format!("sim-{}", lease.id)
}

fn entry_path(dir: &Path, lease_id: &str) -> PathBuf {
    dir.join(lease_id)
}

/// dnsmasq's dhcp-host line: the MAC gets the name (and the name resolves to its address).
fn entry(boot_mac: &str, name: &str) -> String {
    format!("{boot_mac},{name}\n")
}

/// Names the lease's host for dnsmasq. Written whole and renamed in place: dnsmasq reads the
/// directory as files appear.
pub async fn add(dir: &Path, lease: &Lease, boot_mac: &str) -> Result<()> {
    let path = entry_path(dir, &lease.id);
    let partial = dir.join(format!(".{}.partial", lease.id));
    tokio::fs::write(&partial, entry(boot_mac, &host_name(lease)))
        .await
        .with_context(|| format!("writing {}", partial.display()))?;
    tokio::fs::rename(&partial, &path)
        .await
        .with_context(|| format!("renaming {} to {}", partial.display(), path.display()))
}

/// Forgets the lease's host. dnsmasq keeps an entry it read until it restarts, which is harmless:
/// the MAC goes with the lease.
pub async fn remove(dir: &Path, lease_id: &str) -> Result<()> {
    let path = entry_path(dir, lease_id);
    match tokio::fs::remove_file(&path).await {
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
            Err(error).with_context(|| format!("removing {}", path.display()))
        }
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dnsmasq_line() {
        assert_eq!(
            entry("52:54:00:aa:bb:cc", "sim-1a2b3"),
            "52:54:00:aa:bb:cc,sim-1a2b3\n"
        );
    }
}
