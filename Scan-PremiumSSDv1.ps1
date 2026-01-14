<#
.SYNOPSIS
  Scan a subscription for VMs that have DATA disks using Premium SSD (v1).

.DESCRIPTION
  This script enumerates all VMs in a subscription, inspects attached managed data disks,
  and returns any disks with SKUs that indicate Premium (v1) (e.g. "Premium_LRS").
  Outputs objects to the pipeline and can export to CSV.

.PARAMETER SubscriptionId
  SubscriptionId to scan. Required.

.PARAMETER OutputCsv
  Optional path to export found results as CSV.

.PARAMETER VerboseLogging
  Enables additional verbose logging.

.EXAMPLE
  .\Scan-PremiumSSDv1.ps1 -SubscriptionId '00000000-0000-0000-0000-000000000000' -OutputCsv 'premium_v1_disks.csv'
#>

param(
    [Parameter(Mandatory=$true)][string] $SubscriptionId,
    [string] $OutputCsv,
    [switch] $VerboseLogging
)

if ($VerboseLogging) { $VerbosePreference = 'Continue' }

# Ensure Az module is available
if (-not (Get-Module -ListAvailable -Name Az.Accounts)) {
    Write-Error "Az modules not found. Install Az with: Install-Module -Name Az -Force"
    exit 2
}

try {
    Set-AzContext -Subscription $SubscriptionId -ErrorAction Stop
} catch {
    Write-Error "Failed to set subscription context: $_"
    exit 2
}

Write-Host "Scanning subscription $SubscriptionId for Premium (v1) data disks..." -ForegroundColor Cyan

$results = @()

$vms = Get-AzVM -ErrorAction Stop
if (-not $vms) { Write-Host "No VMs found in subscription" -ForegroundColor Yellow }

foreach ($vm in $vms) {
    $rg = $vm.ResourceGroupName
    $vmName = $vm.Name
    $loc = $vm.Location

    foreach ($d in $vm.StorageProfile.DataDisks) {
        if ($null -eq $d.ManagedDisk -or $null -eq $d.ManagedDisk.Id) { continue }

        try {
            $diskId = $d.ManagedDisk.Id
            if ($diskId -match '/resourceGroups/([^/]+)/providers/.*/disks/([^/]+)$') {
                $diskRg = $matches[1]
                $diskName = $matches[2]
            } else {
                throw "Unexpected disk id format: $diskId"
            }
            $disk = Get-AzDisk -ResourceGroupName $diskRg -DiskName $diskName -ErrorAction Stop
        } catch {
            Write-Warning "Failed to fetch disk $($d.ManagedDisk.Id): $_"
            continue
        }

        # PowerShell 5.1 doesn't support the null-conditional operator (?.), so use explicit check
        $skuName = if ($disk.Sku -ne $null) { $disk.Sku.Name } else { $null }

        # Consider Premium (v1) any SKU that starts with 'Premium' but not 'PremiumV2'
        if ($skuName -and $skuName -like 'Premium*' -and $skuName -notlike 'PremiumV2*') {
            $results += [pscustomobject]@{
                SubscriptionId = $SubscriptionId
                ResourceGroup  = $rg
                VMName         = $vmName
                VMLocation     = $loc
                Lun            = $d.Lun
                DataDiskName   = $disk.Name
                DiskId         = $disk.Id
                DiskSku        = $skuName
                DiskSizeGB     = $disk.DiskSizeGb
                DiskState      = $disk.ProvisioningState
            }
        }
    }
}

if ($results.Count -eq 0) {
    Write-Host "No Premium SSD v1 data disks found." -ForegroundColor Green
} else {
    Write-Host "Found $($results.Count) Premium SSD v1 data disk(s)." -ForegroundColor Yellow
    $results | Format-Table -AutoSize
    if ($OutputCsv) {
        $results | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding UTF8
        Write-Host "Exported results to $OutputCsv" -ForegroundColor Green
    }
}

# Emit results to pipeline
return $results
