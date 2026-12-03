# Legacy deployment gotchas

**Status:** Historical. See [Proxmox deployment gotchas](../../gotchas.md) for the current installer.

## Hyper-V / VM Creation (legacy)

> SOC Stack v1.0.0 removed the Hyper-V deployment path. Script and template references below describe the former installer.

### VHDX Sparse File Attribute (Showstopper)
**Symptom:** `Start-VM` or `Resize-VHD` fails with error `0xC03A001A: Virtual hard disk files must be uncompressed and unencrypted and must not be sparse.`

**Cause:** `qemu-img convert` creates VHDX files with the NTFS sparse attribute.

**Fix:** Remove sparse flag BEFORE any Hyper-V operations:
```powershell
fsutil sparse setflag "<path>.vhdx" 0
```

**Order matters:** sparse removal -> resize -> permissions -> create VM. `create-vm.ps1` handles this automatically.

### Cloud-Init Network Config for Hyper-V
**Symptom:** VM boots but never gets an IP address.

**Cause:** Ubuntu cloud images don't auto-configure networking on Hyper-V. The NIC uses the `hv_netvsc` driver.

**Fix:** Include a `network-config` file in the cloud-init ISO that matches by driver:
```yaml
version: 2
ethernets:
  id0:
    match:
      driver: hv_netvsc
    dhcp4: true
```

Using `match: driver: hv_netvsc` is more reliable than hardcoding `eth0`. The `cloud-init/base-network-config.yaml` template handles this.

### Hyper-V Guest IP Reporting
**Symptom:** `(Get-VMNetworkAdapter <vm>).IPAddresses` returns empty.

**Cause:** Hyper-V needs `linux-tools-virtual`/`hyperv-daemons` for guest integration. Cloud images don't have them.

**Workaround:** Use ARP scan: `arp -a | grep "00-15-5d"`. The `find-vm-ip.ps1` script automates this.

### Cloud-Init Only Runs Once
If cloud-init finishes (even with errors), it won't re-run on reboot. To retry: delete the VM, delete the VHDX, reconvert from the original cloud image. No shortcuts.

### Administrator rights in PowerShell
All Hyper-V commands and `fsutil` need admin elevation. Run scripts as Administrator.

### Don't Batch Hyper-V PowerShell Commands
Running multiple Hyper-V cmdlets in rapid succession causes intermittent failures. `create-vm.ps1` runs them one at a time with error checking.

## Cortex first-run wizard

The pinned Cortex release creates its admin account on startup. The installer signs in before provisioning users.

### First User Creation is One-Shot
The `POST /api/user` endpoint without auth only works when zero users exist. After the first user is created, all user management requires auth + CSRF.

## Previous MISP Compose setup

The current installer writes the buffer size directly into the MariaDB command line. The table and volume-reset procedure below describe the previous VM setup.

### MariaDB OOM on Small VMs
**Symptom:** MariaDB container restarts with `Out of memory (Needed 2587885448 bytes)`.

**Cause:** Default InnoDB buffer pool is 2GB.

**Fix:** Set `INNODB_BUFFER_POOL_SIZE=512M` for 4GB VMs. The old recovery procedure used `docker compose down -v` before restarting, which deleted the database volume.

| VM RAM | INNODB_BUFFER_POOL_SIZE |
|--------|------------------------|
| 4GB    | 512M                   |
| 8GB    | 2048M                  |
| 16GB   | 4096M                  |

## Compose installation via cloud-init

The former cloud-init templates installed the Docker Compose v2 CLI plugin. The MISP and TheHive+Cortex deploy scripts now install it inside their LXC containers.
