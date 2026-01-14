<#
.SYNOPSIS
  Migrate Premium SSD v1 managed data disks to Premium SSD v2 (SKU: PremiumV2_LRS).

.DESCRIPTION
  Reads a CSV output from the scan script (or scans the subscription if CSV not provided),
  optionally takes snapshots, and calls Update-AzDisk to change the disk SKU.

.PARAMETER SubscriptionId
  Required subscription id where changes will be performed.

.PARAMETER InputCsv
  Optional CSV file path produced by `Scan-PremiumSSDv1.ps1`. If omitted the script will run a scan.

.PARAMETER WhatIf
  If specified, the script will only report actions and not perform any updates.

.PARAMETER CreateSnapshotBefore
  If specified, the script will create a snapshot for each disk before updating the SKU.

.EXAMPLE
  .\Migrate-PremiumSSDv1ToV2.ps1 -SubscriptionId '<id>' -InputCsv 'premium_v1_disks.csv' -WhatIf
#>

param(
    [Parameter(Mandatory=$true)][string] $SubscriptionId,
    [string] $InputCsv,
    [switch] $WhatIf,
    [switch] $CreateSnapshotBefore,
    [switch] $StopVmDuringMigration
)

# Default to creating snapshots unless explicitly disabled.
if (-not $PSBoundParameters.ContainsKey('CreateSnapshotBefore')) {
    $CreateSnapshotBefore = $true
}

# Default to stopping/deallocating VMs unless explicitly disabled.
if (-not $PSBoundParameters.ContainsKey('StopVmDuringMigration')) {
    $StopVmDuringMigration = $true
}

# Helper: check for availability of PremiumV2 in region (tries az CLI first)
function Test-PremiumV2AvailableInRegion {
    param([string] $region)
    # Try az CLI if available
    try {
        $azPath = (Get-Command az -ErrorAction SilentlyContinue)
        if ($azPath) {
            $out = az vm list-skus --resource-type disks --query "[?name=='PremiumV2_LRS' && contains(locationInfo[0].location, '$region')].{Region:locationInfo[0].location}" -o tsv 2>$null
            return -not [string]::IsNullOrWhiteSpace($out)
        }
    } catch { }

    # Fallback: warn and return $true (we'll let Azure return error if unsupported)
    Write-Host "Could not verify PremiumV2 availability in region $region (az CLI not found). Proceeding with caution." -ForegroundColor Yellow
    return $true
}

Set-AzContext -Subscription $SubscriptionId -ErrorAction Stop

# Acquire targets
if ($InputCsv) {
    if (-not (Test-Path $InputCsv)) { throw "Input CSV '$InputCsv' not found." }
    $targets = Import-Csv $InputCsv
} else {
    $targets = & .\Scan-PremiumSSDv1.ps1 -SubscriptionId $SubscriptionId
    if (-not $targets -or $targets.Count -eq 0) { Write-Host "No targets found. Exiting."; exit 0 }
}

$allVMs = Get-AzVM -ErrorAction Stop
$diskAttachmentInfo = @{}
foreach ($vm in $allVMs) {
    foreach ($d in $vm.StorageProfile.DataDisks) {
        if ($d.ManagedDisk -and $d.ManagedDisk.Id) {
            $diskAttachmentInfo[$d.ManagedDisk.Id] = [pscustomobject]@{
                ResourceGroup = $vm.ResourceGroupName
                VMName        = $vm.Name
                Lun           = $d.Lun
                Caching       = $d.Caching
            }
        }
    }
}

if ($StopVmDuringMigration -and -not $WhatIf) {
    $vmPairs = $targets | Where-Object { $_.VMName -and $_.ResourceGroup } | Select-Object ResourceGroup, VMName -Unique
    $stoppedVMs = New-Object System.Collections.Generic.List[object]

    foreach ($vmPair in $vmPairs) {
        $rg = $vmPair.ResourceGroup
        $name = $vmPair.VMName
        try {
            $vmStatus = Get-AzVM -ResourceGroupName $rg -Name $name -Status -ErrorAction Stop
            $powerState = ($vmStatus.Statuses | Where-Object { $_.Code -like 'PowerState/*' }).DisplayStatus
            if ($powerState -ne 'VM deallocated') {
                Write-Host "Stopping VM $rg/$name (current state: $powerState)..." -ForegroundColor Yellow
                Stop-AzVM -ResourceGroupName $rg -Name $name -Force -ErrorAction Stop

                $deadline = (Get-Date).AddMinutes(15)
                do {
                    Start-Sleep -Seconds 10
                    $vmStatus = Get-AzVM -ResourceGroupName $rg -Name $name -Status -ErrorAction Stop
                    $powerState = ($vmStatus.Statuses | Where-Object { $_.Code -like 'PowerState/*' }).DisplayStatus
                } while ($powerState -ne 'VM deallocated' -and (Get-Date) -lt $deadline)

                if ($powerState -ne 'VM deallocated') {
                    Write-Warning "VM $rg/$name did not reach deallocated state in time."
                } else {
                    Write-Host "VM $rg/$name deallocated." -ForegroundColor Green
                }
                $stoppedVMs.Add($vmPair)
            } else {
                Write-Host "VM $rg/$name already deallocated." -ForegroundColor Gray
            }
        } catch {
            Write-Warning "Failed to stop/deallocate VM ${rg}/${name}: $_"
        }
    }
}

try {
    foreach ($t in $targets) {
        $diskId = $t.DiskId
        if (-not $diskId) { Write-Warning "Missing DiskId for target: $t"; continue }

    try {
        if ($diskId -match '/resourceGroups/([^/]+)/providers/.*/disks/([^/]+)$') {
            $diskRg = $matches[1]
            $diskName = $matches[2]
        } else {
            throw "Unexpected disk id format: $diskId"
        }
        $disk = Get-AzDisk -ResourceGroupName $diskRg -DiskName $diskName -ErrorAction Stop
    } catch {
        Write-Warning "Cannot fetch disk $diskId - $_"; continue
    }

    # Explicitly extract SKU name for PowerShell 5.1 compatibility
    $sku = if ($disk.Sku -ne $null) { $disk.Sku.Name } else { $null }
    if ($sku -like 'PremiumV2*') {
        Write-Host "Skipping $($disk.Name): already PremiumV2 ($sku)" -ForegroundColor Gray
        continue
    }

    # Detect OS disk if attached as OS disk on any VM and skip
    $attachedVMs = $allVMs | Where-Object {
        # OS disk check (ensure ManagedDisk exists before checking Id)
        ($_.StorageProfile.OSDisk.ManagedDisk -ne $null -and $_.StorageProfile.OSDisk.ManagedDisk.Id -eq $disk.Id) -or
        # Data disks check (ensure ManagedDisk exists inside each data disk)
        ($_.StorageProfile.DataDisks | Where-Object { $_.ManagedDisk -and $_.ManagedDisk.Id -eq $disk.Id })
    }

    $isOS = $false
    foreach ($vm in $attachedVMs) {
        if ($vm.StorageProfile.OSDisk.ManagedDisk -ne $null -and $vm.StorageProfile.OSDisk.ManagedDisk.Id -eq $disk.Id) { $isOS = $true }
    }

    if ($isOS) {
        Write-Warning "Skipping $($disk.Name): OS disks cannot be upgraded to PremiumV2."
        continue
    }

    $region = $disk.Location
    if (-not (Test-PremiumV2AvailableInRegion -region $region)) {
        Write-Warning "Region $region may not support PremiumV2_LRS. Skipping $($disk.Name)."
        continue
    }

    Write-Host "Preparing to upgrade disk $($disk.Name) in $region from $sku -> PremiumV2_LRS" -ForegroundColor Yellow

    if ($CreateSnapshotBefore) {
        $timestamp = (Get-Date).ToString('yyyyMMddHHmmss')
        $snapName = "snapshot-$($disk.Name)-$timestamp"
        Write-Host "Snapshot name: $snapName"
        if ($WhatIf) {
            Write-Host "[WhatIf] Would create snapshot $snapName"
        } else {
            try {
                $snapConfig = New-AzSnapshotConfig -SourceUri $disk.Id -Location $disk.Location -CreateOption Copy -SkuName $disk.Sku.Name
                New-AzSnapshot -ResourceGroupName $disk.ResourceGroupName -SnapshotName $snapName -Snapshot $snapConfig -ErrorAction Stop
                Write-Host "Snapshot $snapName created." -ForegroundColor Green
            } catch {
                Write-Error "Failed to create snapshot for $($disk.Name): $_"; continue
            }
        }
    }

    $diskUpdate = New-AzDiskUpdateConfig -SkuName 'PremiumV2_LRS'

        $attachInfo = $diskAttachmentInfo[$disk.Id]
        if ($attachInfo -and $attachInfo.Caching -ne 'None') {
            Write-Host "Setting caching to None for $($attachInfo.VMName) LUN $($attachInfo.Lun) (was $($attachInfo.Caching))" -ForegroundColor Yellow
            if ($WhatIf) {
                Write-Host "[WhatIf] Would update VM $($attachInfo.ResourceGroup)/$($attachInfo.VMName) data disk LUN $($attachInfo.Lun) caching to None"
            } else {
                try {
                    $vmToUpdate = Get-AzVM -ResourceGroupName $attachInfo.ResourceGroup -Name $attachInfo.VMName -ErrorAction Stop
                    $dataDisk = $vmToUpdate.StorageProfile.DataDisks | Where-Object { $_.Lun -eq $attachInfo.Lun }
                    if ($dataDisk) {
                        $dataDisk.Caching = 'None'
                        Update-AzVM -ResourceGroupName $attachInfo.ResourceGroup -VM $vmToUpdate -ErrorAction Stop
                    } else {
                        Write-Warning "Could not find data disk LUN $($attachInfo.Lun) on VM $($attachInfo.VMName)."
                    }
                } catch {
                    Write-Warning "Failed to update caching for VM $($attachInfo.VMName): $_"
                }
            }
        }

        if ($WhatIf) {
            Write-Host "[WhatIf] Would call Update-AzDisk -ResourceGroupName $($disk.ResourceGroupName) -DiskName $($disk.Name) -DiskUpdate <sku update>"
        } else {
            try {
                Update-AzDisk -ResourceGroupName $disk.ResourceGroupName -DiskName $disk.Name -DiskUpdate $diskUpdate -ErrorAction Stop
                Write-Host "SUCCESS: $($disk.Name) -> PremiumV2_LRS" -ForegroundColor Green
            } catch {
                Write-Error "Failed to update disk $($disk.Name): $_"
            }
        }
    }
} finally {
    if ($StopVmDuringMigration -and -not $WhatIf -and $stoppedVMs -and $stoppedVMs.Count -gt 0) {
        foreach ($vmPair in $stoppedVMs) {
            $rg = $vmPair.ResourceGroup
            $name = $vmPair.VMName
            try {
                Write-Host "Starting VM $rg/$name..." -ForegroundColor Yellow
                Start-AzVM -ResourceGroupName $rg -Name $name -ErrorAction Stop
                Write-Host "VM $rg/$name started." -ForegroundColor Green
            } catch {
                Write-Warning "Failed to start VM ${rg}/${name}: $_"
            }
        }
    }
}
