#requires -Version 5.1

[CmdletBinding()]
param(
    [string]$VaultPath,
    [string]$BackupRoot = "$env:USERPROFILE\Documents\DeepSeek-Harness-Backups",
    [string]$BackupName,
    [string]$ObservedDate,
    [switch]$SkipObsidianAppData
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-NormalizedPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    return [System.IO.Path]::GetFullPath($Path).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
}

function Get-RelativePathCompat {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [Parameter(Mandatory = $true)][string]$TargetPath
    )

    $base = Get-NormalizedPath $BasePath
    $target = Get-NormalizedPath $TargetPath
    $separator = [System.IO.Path]::DirectorySeparatorChar
    $baseUri = New-Object System.Uri(($base + $separator))
    $targetUri = New-Object System.Uri($target)
    return [System.Uri]::UnescapeDataString(
        $baseUri.MakeRelativeUri($targetUri).ToString()
    ).Replace('/', $separator)
}

function Test-PathInsideRoot {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $rootPath = Get-NormalizedPath $Root
    $targetPath = Get-NormalizedPath $Path
    $prefix = $rootPath + [System.IO.Path]::DirectorySeparatorChar
    return ($targetPath -eq $rootPath) -or
        $targetPath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoReparsePoint {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-PathInsideRoot -Root $Root -Path $Path)) {
        throw "Path escapes its root: $Path"
    }
    $rootPath = Get-NormalizedPath $Root
    $targetPath = Get-NormalizedPath $Path
    $current = $rootPath
    $rootItem = Get-Item -LiteralPath $rootPath -Force
    if (($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Root is a reparse point: $rootPath"
    }
    foreach ($segment in (Get-RelativePathCompat -BasePath $rootPath -TargetPath $targetPath).Split(
        [System.IO.Path]::DirectorySeparatorChar
    )) {
        if ([string]::IsNullOrWhiteSpace($segment) -or $segment -eq '.') {
            continue
        }
        $current = Join-Path $current $segment
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Reparse point is not allowed in a backup path: $current"
            }
        }
    }
}

function Get-SafeTreeFiles {
    param([Parameter(Mandatory = $true)][string]$Root)

    $rootPath = Get-NormalizedPath $Root
    Assert-NoReparsePoint -Root $rootPath -Path $rootPath
    $files = New-Object System.Collections.ArrayList
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($rootPath)
    while ($queue.Count -gt 0) {
        $directory = $queue.Dequeue()
        foreach ($item in @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)) {
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Reparse point found in backup source: $($item.FullName)"
            }
            if ($item.PSIsContainer) {
                $queue.Enqueue($item.FullName)
            }
            else {
                [void]$files.Add($item)
            }
        }
    }
    return @($files)
}

function Get-FileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)

    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Write-AtomicJson {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value
    )

    $parent = Split-Path -Parent $Path
    [System.IO.Directory]::CreateDirectory($parent) | Out-Null
    $temp = $Path + '.tmp-' + [guid]::NewGuid().ToString('N')
    try {
        [System.IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 12), $script:Utf8NoBom)
        [System.IO.File]::Move($temp, $Path)
    }
    finally {
        if (Test-Path -LiteralPath $temp -PathType Leaf) {
            [System.IO.File]::Delete($temp)
        }
    }
}

function Set-PrivateDirectoryAcl {
    param([Parameter(Mandatory = $true)][string]$Path)

    $identity = New-Object System.Security.Principal.NTAccount("$env:USERDOMAIN\$env:USERNAME")
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetOwner($identity)
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $identity,
        [System.Security.AccessControl.FileSystemRights]::FullControl,
        [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
        [System.Security.AccessControl.PropagationFlags]::None,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
    [void]$acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl

    $verified = Get-Acl -LiteralPath $Path
    $unexpected = @($verified.Access | Where-Object {
        $_.IdentityReference.Value -ine $identity.Value -and
        $_.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow
    })
    if (-not $verified.AreAccessRulesProtected -or $unexpected.Count -gt 0) {
        throw 'Backup ACL is not restricted to the current Windows user.'
    }
}

function Copy-TreeAndBuildManifest {
    param(
        [Parameter(Mandatory = $true)][string]$SourceRoot,
        [Parameter(Mandatory = $true)][string]$DestinationRoot
    )

    $sourceRootPath = Get-NormalizedPath $SourceRoot
    $destinationRootPath = Get-NormalizedPath $DestinationRoot
    [System.IO.Directory]::CreateDirectory($destinationRootPath) | Out-Null
    Assert-NoReparsePoint -Root $destinationRootPath -Path $destinationRootPath
    $entries = New-Object System.Collections.ArrayList
    foreach ($file in @(Get-SafeTreeFiles -Root $sourceRootPath | Sort-Object FullName)) {
        $relative = (Get-RelativePathCompat -BasePath $sourceRootPath -TargetPath $file.FullName).Replace('\', '/')
        if ([System.IO.Path]::IsPathRooted($relative) -or $relative -match '(^|/)\.\.(/|$)') {
            throw "Unsafe relative path during backup: $relative"
        }
        $target = Get-NormalizedPath (Join-Path $destinationRootPath $relative.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
        if (-not (Test-PathInsideRoot -Root $destinationRootPath -Path $target)) {
            throw "Backup target escapes destination: $relative"
        }
        $parent = Split-Path -Parent $target
        [System.IO.Directory]::CreateDirectory($parent) | Out-Null
        Assert-NoReparsePoint -Root $destinationRootPath -Path $parent
        [System.IO.File]::Copy($file.FullName, $target, $false)
        $sourceHash = Get-FileSha256 $file.FullName
        $targetHash = Get-FileSha256 $target
        if ([int64](Get-Item -LiteralPath $target -Force).Length -ne [int64]$file.Length -or $targetHash -ne $sourceHash) {
            throw "Backup verification failed: $relative"
        }
        [void]$entries.Add([pscustomobject][ordered]@{
            path = $relative
            length = [int64]$file.Length
            sha256 = $sourceHash
        })
    }
    return @($entries)
}

if ([string]::IsNullOrWhiteSpace($VaultPath)) {
    $VaultPath = Join-Path $PSScriptRoot '..\..'
}
$VaultPath = Get-NormalizedPath $VaultPath
$BackupRoot = Get-NormalizedPath $BackupRoot
if (-not (Test-Path -LiteralPath $VaultPath -PathType Container)) {
    throw "Vault does not exist: $VaultPath"
}
if (@(Get-Process Obsidian -ErrorAction SilentlyContinue).Count -gt 0) {
    throw 'Obsidian is running. Close every Obsidian process before backup.'
}
Assert-NoReparsePoint -Root $VaultPath -Path $VaultPath

if ([string]::IsNullOrWhiteSpace($BackupName)) {
    $BackupName = (Get-Date).ToString('yyyyMMdd-HHmmss') + '-vault-baseline'
}
if ($BackupName -notmatch '^[A-Za-z0-9._-]+$') {
    throw 'BackupName must be a single safe path segment.'
}
if ([string]::IsNullOrWhiteSpace($ObservedDate)) {
    $ObservedDate = (Get-Date).ToString('yyyy-MM-dd')
}
try {
    [void][datetime]::ParseExact($ObservedDate, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
}
catch {
    throw 'ObservedDate must use yyyy-MM-dd.'
}

[System.IO.Directory]::CreateDirectory($BackupRoot) | Out-Null
Assert-NoReparsePoint -Root $BackupRoot -Path $BackupRoot
$destination = Get-NormalizedPath (Join-Path $BackupRoot $BackupName)
if (Test-PathInsideRoot -Root $VaultPath -Path $destination) {
    throw 'Backup destination must not be inside the Vault.'
}
if (Test-Path -LiteralPath $destination) {
    throw "Backup destination already exists: $destination"
}

$pathBytes = [Text.Encoding]::UTF8.GetBytes($VaultPath.ToLowerInvariant())
$sha = [Security.Cryptography.SHA256]::Create()
try {
    $mutexSuffix = ([BitConverter]::ToString($sha.ComputeHash($pathBytes))).Replace('-', '').Substring(0, 24)
}
finally {
    $sha.Dispose()
}
$mutex = New-Object System.Threading.Mutex($false, "Local\DeepSeekHarnessVaultBackup-$mutexSuffix")
$hasMutex = $false
try {
    $hasMutex = $mutex.WaitOne(0)
    if (-not $hasMutex) {
        throw 'Another Vault backup is already running.'
    }

    [System.IO.Directory]::CreateDirectory($destination) | Out-Null
    Set-PrivateDirectoryAcl -Path $destination
    $vaultCopy = Join-Path $destination 'vault'
    $vaultManifestEntries = @(Copy-TreeAndBuildManifest -SourceRoot $VaultPath -DestinationRoot $vaultCopy)
    $vaultManifestPath = Join-Path $destination 'vault-manifest.json'
    Write-AtomicJson -Path $vaultManifestPath -Value ([pscustomobject][ordered]@{
        schemaVersion = 1
        hashAlgorithm = 'sha256'
        observedDate = $ObservedDate
        sourceName = Split-Path -Leaf $VaultPath
        files = $vaultManifestEntries
    })

    $appDataRelative = $null
    if (-not $SkipObsidianAppData) {
        $appDataSource = Join-Path $env:APPDATA 'obsidian\obsidian.json'
        if (-not (Test-Path -LiteralPath $appDataSource -PathType Leaf)) {
            throw 'Obsidian AppData registry was not found.'
        }
        $appDataTarget = Join-Path $destination 'obsidian-appdata\obsidian.json'
        [System.IO.Directory]::CreateDirectory((Split-Path -Parent $appDataTarget)) | Out-Null
        [System.IO.File]::Copy($appDataSource, $appDataTarget, $false)
        if ((Get-FileSha256 $appDataSource) -ne (Get-FileSha256 $appDataTarget)) {
            throw 'Obsidian AppData backup verification failed.'
        }
        $appDataRelative = 'obsidian-appdata/obsidian.json'
    }

    $windowsClock = (Get-Date).ToString('o')
    $obsidianExe = Join-Path $env:LOCALAPPDATA 'Programs\Obsidian\Obsidian.exe'
    $systemStatePath = Join-Path $destination 'system-state.json'
    Write-AtomicJson -Path $systemStatePath -Value ([pscustomobject][ordered]@{
        observedDate = $ObservedDate
        windowsClock = $windowsClock
        clockDateMismatch = -not $windowsClock.StartsWith($ObservedDate, [System.StringComparison]::Ordinal)
        windowsVersion = [Environment]::OSVersion.Version.ToString()
        user = "$env:USERDOMAIN\$env:USERNAME"
        obsidianVersion = if (Test-Path -LiteralPath $obsidianExe -PathType Leaf) {
            (Get-Item -LiteralPath $obsidianExe).VersionInfo.FileVersion
        } else { $null }
    })

    $payloadPaths = New-Object System.Collections.ArrayList
    foreach ($entry in $vaultManifestEntries) {
        [void]$payloadPaths.Add('vault/' + [string]$entry.path)
    }
    [void]$payloadPaths.Add('vault-manifest.json')
    [void]$payloadPaths.Add('system-state.json')
    if ($null -ne $appDataRelative) {
        [void]$payloadPaths.Add($appDataRelative)
    }
    $packageEntries = @($payloadPaths | Sort-Object | ForEach-Object {
        $payloadPath = Join-Path $destination ([string]$_).Replace('/', [System.IO.Path]::DirectorySeparatorChar)
        [pscustomobject][ordered]@{
            path = [string]$_
            length = [int64](Get-Item -LiteralPath $payloadPath -Force).Length
            sha256 = Get-FileSha256 $payloadPath
        }
    })
    $packageManifestPath = Join-Path $destination 'package-manifest.json'
    Write-AtomicJson -Path $packageManifestPath -Value ([pscustomobject][ordered]@{
        schemaVersion = 1
        hashAlgorithm = 'sha256'
        observedDate = $ObservedDate
        files = $packageEntries
    })

    $restoreRoot = Join-Path $destination 'restore-test'
    $restoreEntries = @(Copy-TreeAndBuildManifest -SourceRoot $vaultCopy -DestinationRoot $restoreRoot)
    $sourceByPath = @{}
    foreach ($entry in $vaultManifestEntries) {
        $sourceByPath[[string]$entry.path] = $entry
    }
    $mismatches = New-Object System.Collections.ArrayList
    foreach ($entry in $restoreEntries) {
        $path = [string]$entry.path
        if (-not $sourceByPath.ContainsKey($path) -or
            [int64]$sourceByPath[$path].length -ne [int64]$entry.length -or
            [string]$sourceByPath[$path].sha256 -cne [string]$entry.sha256) {
            [void]$mismatches.Add($path)
        }
    }
    foreach ($path in $sourceByPath.Keys) {
        if (@($restoreEntries | Where-Object { [string]$_.path -ceq [string]$path }).Count -ne 1) {
            [void]$mismatches.Add([string]$path)
        }
    }
    if ($mismatches.Count -gt 0 -or $restoreEntries.Count -ne $vaultManifestEntries.Count) {
        throw 'Temporary restore verification failed; mismatched paths are intentionally suppressed.'
    }

    $restoreReportPath = Join-Path $destination 'restore-report.json'
    Write-AtomicJson -Path $restoreReportPath -Value ([pscustomobject][ordered]@{
        schemaVersion = 1
        observedDate = $ObservedDate
        windowsClock = (Get-Date).ToString('o')
        sourceFileCount = $vaultManifestEntries.Count
        restoredFileCount = $restoreEntries.Count
        mismatchCount = 0
        packageManifestSha256 = Get-FileSha256 $packageManifestPath
        result = 'passed'
    })

    $evidenceEntries = @('package-manifest.json', 'restore-report.json') | ForEach-Object {
        $path = Join-Path $destination $_
        [pscustomobject][ordered]@{
            path = $_
            length = [int64](Get-Item -LiteralPath $path -Force).Length
            sha256 = Get-FileSha256 $path
        }
    }
    Write-AtomicJson -Path (Join-Path $destination 'evidence-manifest.json') -Value ([pscustomobject][ordered]@{
        schemaVersion = 1
        hashAlgorithm = 'sha256'
        observedDate = $ObservedDate
        files = @($evidenceEntries)
    })

    Set-PrivateDirectoryAcl -Path $destination
    [pscustomobject]@{
        BackupPath = $destination
        VaultFileCount = $vaultManifestEntries.Count
        RestoreFileCount = $restoreEntries.Count
        Result = 'passed'
    } | Format-List
}
finally {
    if ($hasMutex) {
        [void]$mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
