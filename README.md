# Disk SKU Scanner and Migrator

This repo contains two PowerShell scripts to identify Azure VMs with data disks on Premium SSD (v1) and migrate them to Premium SSD v2 (PremiumV2_LRS).

## Prerequisites
- PowerShell with Az modules installed (Az.Accounts, Az.Compute)
  - Install: `Install-Module -Name Az -Force`
- `Connect-AzAccount` and appropriate privileges (Microsoft.Compute/disks/read and write, snapshots/write)
- Optional Azure CLI (`az`) for region SKU checks

## Scripts

1. `Scan-PremiumSSDv1.ps1` - Scans a subscription and lists data disks that are Premium (v1). Example:

```powershell
.\Scan-PremiumSSDv1.ps1 -SubscriptionId '<sub-id>' -OutputCsv 'premium_v1_disks.csv'
```

2. `Migrate-PremiumSSDv1ToV2.ps1` - Migrates disks to `PremiumV2_LRS`. Supports dry-run and optional snapshots.

```powershell
.\Migrate-PremiumSSDv1ToV2.ps1 -SubscriptionId '<sub-id>' -InputCsv 'premium_v1_disks.csv' -WhatIf
.\Migrate-PremiumSSDv1ToV2.ps1 -SubscriptionId '<sub-id>' -InputCsv 'premium_v1_disks.csv' -CreateSnapshotBefore
```

## Safety Notes
- By design, `Migrate-PremiumSSDv1ToV2.ps1` will not convert OS disks; it skips disks attached as OS disks.
- Use `-WhatIf` for a dry run first.
- Consider creating snapshots (`-CreateSnapshotBefore`) or backups prior to making changes.
- Premium SSD v2 availability is region-dependent; the scripts attempt a basic availability check (external `az` helps).

## Secrets and sensitive data
- Do not commit `.env`, `.csv` exports, or any private key material to the repository.
- Use a secure store (Azure Key Vault) or local-only secret management for passwords and keys.

## Next Enhancements
- Add logging to a file or Log Analytics.
- Add targeted resource-group or disk-id filtering.
- Add parallelism for large environments.