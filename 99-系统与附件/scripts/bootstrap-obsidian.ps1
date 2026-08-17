#requires -Version 5.1

[CmdletBinding()]
param(
    [string]$VaultPath,
    [string[]]$PackageId = @(),
    [switch]$VerifyOnly,
    [switch]$AcceptUnknownCompatibility,
    [switch]$RestoreConfiguration
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:MaxAssetBytes = 50MB
$script:ConfigManifestRelativePath = '99-系统与附件/脱敏配置/obsidian-config.lock.json'
$script:ConfigSnapshotRootRelativePath = '99-系统与附件/脱敏配置/obsidian'
$script:TrustedRedirectHosts = @(
    'release-assets.githubusercontent.com',
    'objects.githubusercontent.com',
    'github-releases.githubusercontent.com'
)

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

function Assert-PathInsideRoot {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $rootPath = Get-NormalizedPath $Root
    $targetPath = Get-NormalizedPath $Path
    $prefix = $rootPath + [System.IO.Path]::DirectorySeparatorChar
    if (($targetPath -ne $rootPath) -and (-not $targetPath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase))) {
        throw "Path escapes the Vault: $targetPath"
    }
}

function Assert-NoReparsePoint {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path
    )

    Assert-PathInsideRoot -Root $Root -Path $Path
    $rootPath = Get-NormalizedPath $Root
    $targetPath = Get-NormalizedPath $Path
    $current = $rootPath

    $rootItem = Get-Item -LiteralPath $rootPath -Force
    if (($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Vault root is a reparse point: $rootPath"
    }

    $relative = Get-RelativePathCompat -BasePath $rootPath -TargetPath $targetPath
    if (($relative -eq '.') -or [string]::IsNullOrWhiteSpace($relative)) {
        return
    }

    foreach ($segment in $relative.Split([System.IO.Path]::DirectorySeparatorChar)) {
        if ([string]::IsNullOrWhiteSpace($segment)) {
            continue
        }
        $current = Join-Path $current $segment
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Reparse point is not allowed in an install path: $current"
            }
        }
    }
}

function Get-FileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)

    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-CoreVersion {
    param([Parameter(Mandatory = $true)][string]$Value)

    if ($Value -notmatch '^(\d+)\.(\d+)\.(\d+)') {
        throw "Unsupported version format: $Value"
    }
    return New-Object System.Version([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
}

function Test-InstalledAsset {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Asset
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Installed asset is a reparse point: $Path"
    }
    if ([int64]$item.Length -ne [int64]$Asset.size) {
        return $false
    }
    return (Get-FileSha256 $Path) -eq ([string]$Asset.sha256).ToLowerInvariant()
}

function Assert-InitialAssetUri {
    param(
        [Parameter(Mandatory = $true)][uri]$Uri,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Tag,
        [Parameter(Mandatory = $true)][string]$AssetName
    )

    if (($Uri.Scheme -ne 'https') -or ($Uri.DnsSafeHost -ine 'github.com')) {
        throw "Asset URL must use HTTPS on github.com: $Uri"
    }
    if ((-not [string]::IsNullOrEmpty($Uri.Query)) -or (-not [string]::IsNullOrEmpty($Uri.Fragment))) {
        throw "Locked asset URL must not contain a query or fragment: $Uri"
    }
    if ($Uri.AbsolutePath -match '(?i)%2f|%5c') {
        throw "Encoded path separators are not allowed: $Uri"
    }

    $expectedPath = '/' + $Repo + '/releases/download/' +
        [uri]::EscapeDataString($Tag) + '/' + [uri]::EscapeDataString($AssetName)
    if ($Uri.AbsolutePath -cne $expectedPath) {
        throw "Asset URL does not match repo/tag/name: $Uri"
    }
}

function Assert-RedirectUri {
    param([Parameter(Mandatory = $true)][uri]$Uri)

    if ($Uri.Scheme -ne 'https') {
        throw "Redirect must remain on HTTPS: $Uri"
    }
    if ($script:TrustedRedirectHosts -inotcontains $Uri.DnsSafeHost) {
        throw "Untrusted download redirect host: $($Uri.DnsSafeHost)"
    }
    if (-not [string]::IsNullOrEmpty($Uri.Fragment)) {
        throw "Redirect fragments are not allowed: $Uri"
    }
}

function Invoke-TrustedDownload {
    param(
        [Parameter(Mandatory = $true)][uri]$Uri,
        [Parameter(Mandatory = $true)][string]$OutFile,
        [Parameter(Mandatory = $true)][int64]$ExpectedSize
    )

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(5)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('DeepSeek-Harness-Vault-Bootstrap/1.0')
    $current = $Uri

    try {
        for ($redirectCount = 0; $redirectCount -le 5; $redirectCount++) {
            $response = $client.GetAsync(
                $current,
                [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
            ).GetAwaiter().GetResult()
            try {
                $status = [int]$response.StatusCode
                if ($status -in @(301, 302, 303, 307, 308)) {
                    if ($redirectCount -eq 5) {
                        throw "Too many redirects while downloading $Uri"
                    }
                    $location = $response.Headers.Location
                    if ($null -eq $location) {
                        throw "Redirect has no Location header: $current"
                    }
                    if (-not $location.IsAbsoluteUri) {
                        $location = New-Object System.Uri($current, $location)
                    }
                    Assert-RedirectUri $location
                    $current = $location
                    continue
                }

                if (-not $response.IsSuccessStatusCode) {
                    throw "Download failed with HTTP ${status}: $current"
                }
                $contentLength = $response.Content.Headers.ContentLength
                if (($null -ne $contentLength) -and ([int64]$contentLength -ne $ExpectedSize)) {
                    throw "Content-Length mismatch for $Uri"
                }

                $inputStream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
                $outputStream = New-Object System.IO.FileStream(
                    $OutFile,
                    [System.IO.FileMode]::CreateNew,
                    [System.IO.FileAccess]::Write,
                    [System.IO.FileShare]::None
                )
                try {
                    $buffer = New-Object byte[] 81920
                    [int64]$total = 0
                    while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $total += $read
                        if (($total -gt $ExpectedSize) -or ($total -gt $script:MaxAssetBytes)) {
                            throw "Download exceeded the locked size for $Uri"
                        }
                        $outputStream.Write($buffer, 0, $read)
                    }
                    $outputStream.Flush($true)
                }
                finally {
                    $outputStream.Dispose()
                    $inputStream.Dispose()
                }

                if ($total -ne $ExpectedSize) {
                    throw "Downloaded size mismatch for $Uri"
                }
                return
            }
            finally {
                $response.Dispose()
            }
        }
    }
    finally {
        $client.Dispose()
        $handler.Dispose()
    }
}

function Read-LockFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        throw "Invalid lock JSON: $Path"
    }
}

function Assert-AssetSpec {
    param(
        [Parameter(Mandatory = $true)]$Spec,
        [Parameter(Mandatory = $true)]$Asset
    )

    $name = [string]$Asset.name
    if ([string]::IsNullOrWhiteSpace($name) -or
        ([System.IO.Path]::GetFileName($name) -cne $name) -or
        $name.Contains('/') -or $name.Contains('\')) {
        throw "Unsafe asset name in $($Spec.id): $name"
    }
    if ([int64]$Asset.size -le 0 -or [int64]$Asset.size -gt $script:MaxAssetBytes) {
        throw "Invalid asset size in $($Spec.id)/$name"
    }
    if ([string]$Asset.sha256 -notmatch '^[a-fA-F0-9]{64}$') {
        throw "Invalid SHA-256 in $($Spec.id)/$name"
    }
    $uri = New-Object System.Uri([string]$Asset.url)
    Assert-InitialAssetUri -Uri $uri -Repo ([string]$Spec.repo) -Tag ([string]$Spec.tag) -AssetName $name
}

function Assert-Manifest {
    param(
        [Parameter(Mandatory = $true)][string]$Kind,
        [Parameter(Mandatory = $true)]$Spec,
        [Parameter(Mandatory = $true)][string]$ManifestPath,
        [switch]$AllowUnknownCompatibility
    )

    try {
        $manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        throw "Invalid manifest JSON for $($Spec.id)"
    }

    if ($Kind -eq 'plugin') {
        if ([string]$manifest.id -cne [string]$Spec.id) {
            throw "Manifest ID mismatch for $($Spec.id)"
        }
    }
    elseif ([string]$manifest.name -cne [string]$Spec.id) {
        throw "Theme manifest name mismatch for $($Spec.id)"
    }

    if ([string]$manifest.version -cne [string]$Spec.version) {
        throw "Manifest version mismatch for $($Spec.id)"
    }

    if ($null -eq $Spec.minAppVersion) {
        if (-not $AllowUnknownCompatibility) {
            throw "$($Spec.id) has no locked minAppVersion. Re-run with -AcceptUnknownCompatibility after review."
        }
    }
    elseif ([string]$manifest.minAppVersion -cne [string]$Spec.minAppVersion) {
        throw "Manifest minAppVersion mismatch for $($Spec.id)"
    }
}

function Assert-NoUntrackedExecutableFiles {
    param(
        [Parameter(Mandatory = $true)][string]$VaultRoot,
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)]$Spec
    )

    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
        return
    }
    Assert-NoReparsePoint -Root $VaultRoot -Path $Destination
    $lockedNames = @($Spec.assets | ForEach-Object { [string]$_.name })
    $executableExtensions = @('.js', '.mjs', '.cjs', '.node', '.dll', '.exe', '.cmd', '.bat', '.ps1', '.sh')
    foreach ($item in @(Get-ChildItem -LiteralPath $Destination -Recurse -Force)) {
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Reparse point exists inside package directory: $($Spec.id)"
        }
        if (-not $item.PSIsContainer -and $executableExtensions -icontains $item.Extension) {
            $relative = Get-RelativePathCompat -BasePath $Destination -TargetPath $item.FullName
            if ($relative.Contains([System.IO.Path]::DirectorySeparatorChar) -or $lockedNames -cnotcontains $relative) {
                throw "Untracked executable file exists in package directory: $($Spec.id)/$relative"
            }
        }
    }
}

function Get-ConfigurationSnapshotEntries {
    param(
        [Parameter(Mandatory = $true)][string]$VaultRoot,
        [Parameter(Mandatory = $true)][string]$RequiredAppVersion,
        [Parameter(Mandatory = $true)]$PluginLock
    )

    $expected = @{
        'core-plugins.json' = '.obsidian/core-plugins.json'
        'app.json' = '.obsidian/app.json'
        'templates.json' = '.obsidian/templates.json'
        'daily-notes.json' = '.obsidian/daily-notes.json'
        'types.json' = '.obsidian/types.json'
        'plugins/quickadd/data.json' = '.obsidian/plugins/quickadd/data.json'
        'plugins/templater-obsidian/data.json' = '.obsidian/plugins/templater-obsidian/data.json'
        'plugins/homepage/data.json' = '.obsidian/plugins/homepage/data.json'
        'plugins/obsidian-minimal-settings/data.json' = '.obsidian/plugins/obsidian-minimal-settings/data.json'
        'snippets/dsh-engineering.css' = '.obsidian/snippets/dsh-engineering.css'
        'appearance.json' = '.obsidian/appearance.json'
        'workspaces.json' = '.obsidian/workspaces.json'
        'community-plugins.json' = '.obsidian/community-plugins.json'
    }

    $manifestPath = Get-NormalizedPath (Join-Path $VaultRoot $script:ConfigManifestRelativePath)
    Assert-PathInsideRoot -Root $VaultRoot -Path $manifestPath
    Assert-NoReparsePoint -Root $VaultRoot -Path $manifestPath
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "Configuration snapshot manifest is missing: $($script:ConfigManifestRelativePath)"
    }
    $manifest = Read-LockFile $manifestPath
    if ([int]$manifest.schemaVersion -ne 1 -or
        [string]$manifest.hashAlgorithm -cne 'sha256' -or
        [string]$manifest.snapshotRoot -cne $script:ConfigSnapshotRootRelativePath -or
        [string]$manifest.targetAppVersion -cne $RequiredAppVersion) {
        throw 'Unsupported or mismatched configuration snapshot manifest.'
    }

    $snapshotRoot = Get-NormalizedPath (Join-Path $VaultRoot $script:ConfigSnapshotRootRelativePath)
    Assert-PathInsideRoot -Root $VaultRoot -Path $snapshotRoot
    Assert-NoReparsePoint -Root $VaultRoot -Path $snapshotRoot
    if (-not (Test-Path -LiteralPath $snapshotRoot -PathType Container)) {
        throw 'Configuration snapshot root is missing.'
    }

    $entries = New-Object System.Collections.ArrayList
    $seenSources = @{}
    $seenTargets = @{}
    $values = @{}
    foreach ($entry in @($manifest.files)) {
        $source = ([string]$entry.source).Replace('\', '/')
        $target = ([string]$entry.target).Replace('\', '/')
        if (-not $expected.ContainsKey($source) -or [string]$expected[$source] -cne $target) {
            throw "Configuration mapping is not allowlisted: $source"
        }
        if ($seenSources.ContainsKey($source) -or $seenTargets.ContainsKey($target)) {
            throw "Duplicate configuration mapping: $source"
        }
        if ([int64]$entry.size -le 0 -or [string]$entry.sha256 -notmatch '^[a-fA-F0-9]{64}$') {
            throw "Invalid configuration integrity metadata: $source"
        }
        $seenSources[$source] = $true
        $seenTargets[$target] = $true

        $sourcePath = Get-NormalizedPath (Join-Path $snapshotRoot $source.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
        $targetPath = Get-NormalizedPath (Join-Path $VaultRoot $target.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
        Assert-PathInsideRoot -Root $snapshotRoot -Path $sourcePath
        Assert-PathInsideRoot -Root $VaultRoot -Path $targetPath
        Assert-NoReparsePoint -Root $snapshotRoot -Path $sourcePath
        Assert-NoReparsePoint -Root $VaultRoot -Path (Split-Path -Parent $targetPath)
        if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
            throw "Configuration snapshot file is missing: $source"
        }
        $sourceItem = Get-Item -LiteralPath $sourcePath -Force
        if ([int64]$sourceItem.Length -ne [int64]$entry.size -or
            (Get-FileSha256 $sourcePath) -ne ([string]$entry.sha256).ToLowerInvariant()) {
            throw "Configuration snapshot integrity failed: $source"
        }
        if ([System.IO.Path]::GetExtension($sourcePath) -ieq '.json') {
            $values[$target] = Read-LockFile $sourcePath
        }
        [void]$entries.Add([pscustomobject]@{
            Source = $source
            Target = $target
            SourcePath = $sourcePath
            TargetPath = $targetPath
            Size = [int64]$entry.size
            Sha256 = ([string]$entry.sha256).ToLowerInvariant()
        })
    }
    if ($seenSources.Count -ne $expected.Count) {
        throw 'Configuration snapshot manifest is incomplete.'
    }
    foreach ($source in $expected.Keys) {
        if (-not $seenSources.ContainsKey($source)) {
            throw "Configuration snapshot mapping is missing: $source"
        }
    }

    $core = $values['.obsidian/core-plugins.json']
    foreach ($requiredCore in @('bases', 'workspaces', 'properties')) {
        if (-not [bool]$core.$requiredCore) {
            throw "Required core plugin is disabled in the snapshot: $requiredCore"
        }
    }
    if ([bool]$core.sync -or [bool]$core.publish) {
        throw 'Sync and Publish must remain disabled in the configuration snapshot.'
    }

    $community = @($values['.obsidian/community-plugins.json'] | ForEach-Object { [string]$_ })
    $expectedEnabled = @('obsidian-minimal-settings', 'obsidian-style-settings', 'templater-obsidian', 'quickadd', 'homepage')
    $lockedIds = @($PluginLock.plugins | ForEach-Object { [string]$_.id })
    $blockedIds = @($PluginLock.blocked | ForEach-Object { [string]$_.id })
    if ($community.Count -ne $expectedEnabled.Count -or
        @($community | Where-Object { $expectedEnabled -inotcontains $_ }).Count -gt 0 -or
        @($expectedEnabled | Where-Object { $community -inotcontains $_ }).Count -gt 0 -or
        @($community | Where-Object { $lockedIds -inotcontains $_ -or $blockedIds -icontains $_ }).Count -gt 0) {
        throw 'Community plugin snapshot differs from the approved first-stage allowlist.'
    }

    $quickAdd = $values['.obsidian/plugins/quickadd/data.json']
    $quickAddKeys = @($quickAdd.PSObject.Properties.Name)
    $allowedQuickAddKeys = @('choices', 'templateFolderPaths', 'templateFolderLauncherRow', 'disableOnlineFeatures', 'enableUriCallbacks', 'enableRibbonIcon', 'globalVariables', 'version')
    if (@($quickAddKeys | Where-Object { $allowedQuickAddKeys -cnotcontains $_ }).Count -gt 0 -or
        -not [bool]$quickAdd.disableOnlineFeatures -or [bool]$quickAdd.enableUriCallbacks -or
        @($quickAdd.globalVariables.PSObject.Properties).Count -ne 0 -or @($quickAdd.choices).Count -ne 4 -or
        @($quickAdd.choices | Where-Object { [string]$_.type -cne 'Template' -or -not [bool]$_.command }).Count -gt 0) {
        throw 'QuickAdd snapshot contains unapproved capabilities or state.'
    }
    $templater = $values['.obsidian/plugins/templater-obsidian/data.json']
    if ([string]$templater.templates_folder -cne '90-模板' -or
        -not [string]::IsNullOrEmpty([string]$templater.shell_path) -or
        -not [string]::IsNullOrEmpty([string]$templater.user_scripts_folder) -or
        [string]$templater.trigger_on_file_creation_mode -cne 'none' -or
        @($templater.startup_templates).Count -ne 0 -or @($templater.folder_templates).Count -ne 0 -or
        @($templater.file_templates).Count -ne 0) {
        throw 'Templater snapshot enables an unapproved execution path.'
    }
    $homepage = $values['.obsidian/plugins/homepage/data.json'].homepages.'Main Homepage'
    if ([string]$homepage.kind -cne 'Workspace' -or [string]$homepage.value -cne 'DeepSeek Harness' -or
        -not [bool]$homepage.openOnStartup -or @($homepage.commands).Count -ne 0) {
        throw 'Homepage snapshot must load the approved Workspace without commands.'
    }
    $workspaceEntry = @($entries | Where-Object { $_.Target -ceq '.obsidian/workspaces.json' })[0]
    $workspace = $values['.obsidian/workspaces.json']
    $workspaceRaw = Get-Content -LiteralPath $workspaceEntry.SourcePath -Raw -Encoding UTF8
    $workspaceNames = @($workspace.workspaces.PSObject.Properties.Name)
    if ([string]$workspace.active -cne 'DeepSeek Harness' -or $workspaceNames.Count -ne 1 -or
        $workspaceNames[0] -cne 'DeepSeek Harness' -or
        $workspaceRaw -notmatch [regex]::Escape('00-控制台/DeepSeek Harness 控制台.md') -or
        $workspaceRaw -match '(?i)claudian-view|欢迎\.md' -or
        $workspaceRaw -match '"(?:query|searchQuery)"\s*:\s*"[^"\s]+') {
        throw 'Workspace snapshot contains stale, unsafe or unexpected state.'
    }
    $appearance = $values['.obsidian/appearance.json']
    if ([string]$appearance.cssTheme -cne 'Minimal' -or @($appearance.enabledCssSnippets).Count -ne 1 -or
        [string]$appearance.enabledCssSnippets[0] -cne 'dsh-engineering') {
        throw 'Appearance snapshot differs from the approved theme and snippet.'
    }
    $cssEntry = @($entries | Where-Object { $_.Target -ceq '.obsidian/snippets/dsh-engineering.css' })[0]
    $css = Get-Content -LiteralPath $cssEntry.SourcePath -Raw -Encoding UTF8
    if ($css -match '(?i)@import|url\s*\(\s*["'']?\s*(?:https?:|data:)') {
        throw 'CSS snapshot references remote or embedded content.'
    }

    return @($entries)
}

function Test-ConfigurationTargets {
    param([Parameter(Mandatory = $true)]$Entries)

    foreach ($entry in @($Entries)) {
        if (-not (Test-Path -LiteralPath $entry.TargetPath -PathType Leaf)) {
            throw "Configuration target is missing: $($entry.Target)"
        }
        $item = Get-Item -LiteralPath $entry.TargetPath -Force
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or
            [int64]$item.Length -ne [int64]$entry.Size -or
            (Get-FileSha256 $entry.TargetPath) -ne [string]$entry.Sha256) {
            throw "Configuration target differs from the snapshot: $($entry.Target)"
        }
    }
}

function Restore-ConfigurationSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$VaultRoot,
        [Parameter(Mandatory = $true)][string]$StagingRoot,
        [Parameter(Mandatory = $true)]$Entries
    )

    $configStage = Join-Path $StagingRoot 'configuration'
    [System.IO.Directory]::CreateDirectory($configStage) | Out-Null
    Assert-NoReparsePoint -Root $VaultRoot -Path $configStage
    $pending = New-Object System.Collections.ArrayList
    $index = 0
    foreach ($entry in @($Entries)) {
        $index++
        $targetParent = Split-Path -Parent $entry.TargetPath
        [System.IO.Directory]::CreateDirectory($targetParent) | Out-Null
        Assert-NoReparsePoint -Root $VaultRoot -Path $targetParent
        $stagePath = Join-Path $configStage (('{0:D2}-' -f $index) + [System.IO.Path]::GetFileName($entry.SourcePath))
        [System.IO.File]::Copy($entry.SourcePath, $stagePath, $false)
        if ([int64](Get-Item -LiteralPath $stagePath -Force).Length -ne [int64]$entry.Size -or
            (Get-FileSha256 $stagePath) -ne [string]$entry.Sha256) {
            throw "Configuration staging verification failed: $($entry.Source)"
        }
        [void]$pending.Add([pscustomobject]@{
            Entry = $entry
            Stage = $stagePath
            Target = $entry.TargetPath
        })
    }

    $changes = New-Object System.Collections.ArrayList
    $committed = $false
    try {
        foreach ($item in @($pending)) {
            $backup = $null
            if (Test-Path -LiteralPath $item.Target -PathType Leaf) {
                $backup = $item.Target + '.bootstrap-backup-' + [guid]::NewGuid().ToString('N')
                [System.IO.File]::Replace($item.Stage, $item.Target, $backup, $true)
                $action = 'replaced'
            }
            else {
                [System.IO.File]::Move($item.Stage, $item.Target)
                $action = 'created'
            }
            [void]$changes.Add([pscustomobject]@{
                Action = $action
                Target = $item.Target
                Backup = $backup
                Entry = $item.Entry
            })
        }
        Test-ConfigurationTargets -Entries $Entries
        $committed = $true
    }
    catch {
        $rollbackErrors = New-Object System.Collections.ArrayList
        for ($changeIndex = $changes.Count - 1; $changeIndex -ge 0; $changeIndex--) {
            $change = $changes[$changeIndex]
            try {
                if ($change.Action -eq 'created') {
                    if (Test-Path -LiteralPath $change.Target -PathType Leaf) {
                        [System.IO.File]::Delete($change.Target)
                    }
                }
                elseif (($null -ne $change.Backup) -and (Test-Path -LiteralPath $change.Backup -PathType Leaf)) {
                    if (Test-Path -LiteralPath $change.Target -PathType Leaf) {
                        $discard = $change.Target + '.rollback-discard-' + [guid]::NewGuid().ToString('N')
                        [System.IO.File]::Replace($change.Backup, $change.Target, $discard, $true)
                        if (Test-Path -LiteralPath $discard -PathType Leaf) {
                            [System.IO.File]::Delete($discard)
                        }
                    }
                    else {
                        [System.IO.File]::Move($change.Backup, $change.Target)
                    }
                }
            }
            catch {
                [void]$rollbackErrors.Add($_.Exception.Message)
            }
        }
        if ($rollbackErrors.Count -gt 0) {
            throw "Configuration restore failed and rollback was incomplete: $($rollbackErrors -join '; ')"
        }
        throw
    }

    if ($committed) {
        foreach ($change in @($changes)) {
            if (($null -ne $change.Backup) -and (Test-Path -LiteralPath $change.Backup -PathType Leaf)) {
                try {
                    [System.IO.File]::Delete($change.Backup)
                }
                catch {
                    Write-Warning "Configuration restore succeeded but a backup file remains: $($change.Backup)"
                }
            }
        }
    }
    return [pscustomobject]@{ Kind = 'configuration'; Id = 'obsidian-config'; Status = 'restored'; Changed = $changes.Count }
}

function Remove-StagingTree {
    param(
        [Parameter(Mandatory = $true)][string]$VaultRoot,
        [Parameter(Mandatory = $true)][string]$StagingRoot
    )

    if (-not (Test-Path -LiteralPath $StagingRoot)) {
        return
    }
    Assert-PathInsideRoot -Root $VaultRoot -Path $StagingRoot
    Get-ChildItem -LiteralPath $StagingRoot -Recurse -Force -File | ForEach-Object {
        [System.IO.File]::Delete($_.FullName)
    }
    Get-ChildItem -LiteralPath $StagingRoot -Recurse -Force -Directory |
        Sort-Object { $_.FullName.Length } -Descending |
        ForEach-Object { [System.IO.Directory]::Delete($_.FullName, $false) }
    [System.IO.Directory]::Delete($StagingRoot, $false)
}

function Install-LockedPackage {
    param(
        [Parameter(Mandatory = $true)][string]$VaultRoot,
        [Parameter(Mandatory = $true)][string]$StagingRoot,
        [Parameter(Mandatory = $true)][string]$Kind,
        [Parameter(Mandatory = $true)]$Spec,
        [switch]$OnlyVerify,
        [switch]$AllowUnknownCompatibility
    )

    $baseFolder = if ($Kind -eq 'theme') { '.obsidian\themes' } else { '.obsidian\plugins' }
    $destination = Join-Path (Join-Path $VaultRoot $baseFolder) ([string]$Spec.id)
    Assert-PathInsideRoot -Root $VaultRoot -Path $destination
    if (-not $OnlyVerify) {
        [System.IO.Directory]::CreateDirectory($destination) | Out-Null
    }
    if (Test-Path -LiteralPath $destination) {
        Assert-NoReparsePoint -Root $VaultRoot -Path $destination
    }

    $packageStage = Join-Path $StagingRoot ($Kind + '-' + [string]$Spec.id)
    if (-not $OnlyVerify) {
        [System.IO.Directory]::CreateDirectory($packageStage) | Out-Null
        Assert-NoReparsePoint -Root $VaultRoot -Path $packageStage
    }

    $candidates = @{}
    $pending = New-Object System.Collections.ArrayList
    foreach ($asset in @($Spec.assets)) {
        $target = Join-Path $destination ([string]$asset.name)
        Assert-PathInsideRoot -Root $VaultRoot -Path $target
        if (Test-InstalledAsset -Path $target -Asset $asset) {
            $candidates[[string]$asset.name] = $target
            continue
        }
        if ($OnlyVerify) {
            throw "Missing or changed installed asset: $($Spec.id)/$($asset.name)"
        }

        $stagePath = Join-Path $packageStage ([string]$asset.name)
        $downloadSucceeded = $false
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            if (Test-Path -LiteralPath $stagePath -PathType Leaf) {
                [System.IO.File]::Delete($stagePath)
            }
            try {
                Invoke-TrustedDownload -Uri (New-Object System.Uri([string]$asset.url)) -OutFile $stagePath -ExpectedSize ([int64]$asset.size)
                $downloadSucceeded = $true
                break
            }
            catch {
                if (Test-Path -LiteralPath $stagePath -PathType Leaf) {
                    [System.IO.File]::Delete($stagePath)
                }
                if ($attempt -eq 3) {
                    throw
                }
                Start-Sleep -Seconds ([math]::Pow(2, $attempt - 1))
            }
        }
        if (-not $downloadSucceeded) {
            throw "Download did not complete: $($Spec.id)/$($asset.name)"
        }
        if ((Get-FileSha256 $stagePath) -ne ([string]$asset.sha256).ToLowerInvariant()) {
            throw "Downloaded SHA-256 mismatch: $($Spec.id)/$($asset.name)"
        }
        $candidates[[string]$asset.name] = $stagePath
        [void]$pending.Add([pscustomobject]@{
            Asset = $asset
            Stage = $stagePath
            Target = $target
        })
    }

    if (-not $candidates.ContainsKey('manifest.json')) {
        throw "Locked package has no manifest.json: $($Spec.id)"
    }
    Assert-Manifest -Kind $Kind -Spec $Spec -ManifestPath $candidates['manifest.json'] -AllowUnknownCompatibility:$AllowUnknownCompatibility
    Assert-NoUntrackedExecutableFiles -VaultRoot $VaultRoot -Destination $destination -Spec $Spec

    if ($OnlyVerify) {
        return [pscustomobject]@{ Kind = $Kind; Id = [string]$Spec.id; Status = 'verified'; Changed = 0 }
    }

    $changes = New-Object System.Collections.ArrayList
    $committed = $false
    try {
        foreach ($item in @($pending)) {
            $backup = $null
            if (Test-Path -LiteralPath $item.Target -PathType Leaf) {
                $backup = $item.Target + '.bootstrap-backup-' + [guid]::NewGuid().ToString('N')
                [System.IO.File]::Replace($item.Stage, $item.Target, $backup, $true)
                $action = 'replaced'
            }
            else {
                [System.IO.File]::Move($item.Stage, $item.Target)
                $action = 'created'
            }
            [void]$changes.Add([pscustomobject]@{
                Action = $action
                Target = $item.Target
                Backup = $backup
                Asset = $item.Asset
            })
        }

        Assert-Manifest -Kind $Kind -Spec $Spec -ManifestPath (Join-Path $destination 'manifest.json') -AllowUnknownCompatibility:$AllowUnknownCompatibility
        foreach ($change in @($changes)) {
            if (-not (Test-InstalledAsset -Path $change.Target -Asset $change.Asset)) {
                throw "Post-install verification failed: $($Spec.id)/$($change.Asset.name)"
            }
        }
        Assert-NoUntrackedExecutableFiles -VaultRoot $VaultRoot -Destination $destination -Spec $Spec
        $committed = $true
    }
    catch {
        $rollbackErrors = New-Object System.Collections.ArrayList
        for ($index = $changes.Count - 1; $index -ge 0; $index--) {
            $change = $changes[$index]
            try {
                if ($change.Action -eq 'created') {
                    if (Test-Path -LiteralPath $change.Target -PathType Leaf) {
                        [System.IO.File]::Delete($change.Target)
                    }
                }
                elseif (($null -ne $change.Backup) -and (Test-Path -LiteralPath $change.Backup -PathType Leaf)) {
                    if (Test-Path -LiteralPath $change.Target -PathType Leaf) {
                        $discard = $change.Target + '.rollback-discard-' + [guid]::NewGuid().ToString('N')
                        [System.IO.File]::Replace($change.Backup, $change.Target, $discard, $true)
                        if (Test-Path -LiteralPath $discard -PathType Leaf) {
                            [System.IO.File]::Delete($discard)
                        }
                    }
                    else {
                        [System.IO.File]::Move($change.Backup, $change.Target)
                    }
                }
            }
            catch {
                [void]$rollbackErrors.Add($_.Exception.Message)
            }
        }
        if ($rollbackErrors.Count -gt 0) {
            throw "Install failed and rollback was incomplete for $($Spec.id): $($rollbackErrors -join '; ')"
        }
        throw
    }

    if ($committed) {
        foreach ($change in @($changes)) {
            if (($null -ne $change.Backup) -and (Test-Path -LiteralPath $change.Backup -PathType Leaf)) {
                try {
                    [System.IO.File]::Delete($change.Backup)
                }
                catch {
                    Write-Warning "Package install succeeded but a backup file remains: $($change.Backup)"
                }
            }
        }
    }

    return [pscustomobject]@{
        Kind = $Kind
        Id = [string]$Spec.id
        Status = if ($changes.Count -eq 0) { 'already-current' } else { 'installed' }
        Changed = $changes.Count
    }
}

if ([string]::IsNullOrWhiteSpace($VaultPath)) {
    $VaultPath = Join-Path $PSScriptRoot '..\..'
}
$VaultPath = Get-NormalizedPath $VaultPath
if (-not (Test-Path -LiteralPath $VaultPath -PathType Container)) {
    throw "Vault does not exist: $VaultPath"
}
Assert-NoReparsePoint -Root $VaultPath -Path $VaultPath

$pathBytes = [Text.Encoding]::UTF8.GetBytes($VaultPath.ToLowerInvariant())
$sha = [Security.Cryptography.SHA256]::Create()
try {
    $mutexSuffix = ([BitConverter]::ToString($sha.ComputeHash($pathBytes))).Replace('-', '').Substring(0, 24)
}
finally {
    $sha.Dispose()
}
$mutex = New-Object System.Threading.Mutex($false, "Local\DeepSeekHarnessObsidianBootstrap-$mutexSuffix")
$hasMutex = $false
try {
    $hasMutex = $mutex.WaitOne(0)
    if (-not $hasMutex) {
        throw 'Another Obsidian bootstrap is already running for this Vault.'
    }

    $obsidianFolder = Join-Path $VaultPath '.obsidian'
    if (-not (Test-Path -LiteralPath $obsidianFolder -PathType Container)) {
        throw "Not an Obsidian Vault: $VaultPath"
    }
    Assert-NoReparsePoint -Root $VaultPath -Path $obsidianFolder

    if (((-not $VerifyOnly) -or $RestoreConfiguration) -and
        @(Get-Process Obsidian -ErrorAction SilentlyContinue).Count -gt 0) {
        throw 'Obsidian is running. Close every Obsidian process before installing assets or checking/restoring configuration.'
    }
    if ($RestoreConfiguration -and $PackageId.Count -gt 0) {
        throw 'Configuration restore requires the complete locked package set; do not combine it with -PackageId.'
    }

    $themeLockPath = Join-Path $VaultPath 'obsidian-theme.lock.json'
    $pluginLockPath = Join-Path $VaultPath 'obsidian-plugins.lock.json'
    $themeLock = Read-LockFile $themeLockPath
    $pluginLock = Read-LockFile $pluginLockPath

    foreach ($lock in @($themeLock, $pluginLock)) {
        if ([int]$lock.schemaVersion -ne 1 -or [string]$lock.hashAlgorithm -cne 'sha256') {
            throw 'Unsupported Obsidian lock schema or hash algorithm.'
        }
    }
    if ([string]$themeLock.minObsidianAppVersion -cne [string]$pluginLock.minObsidianAppVersion) {
        throw 'Theme and plugin locks target different Obsidian App versions.'
    }

    $packages = New-Object System.Collections.ArrayList
    foreach ($theme in @($themeLock.themes)) {
        [void]$packages.Add([pscustomobject]@{ Kind = 'theme'; Order = 0; Spec = $theme })
    }
    foreach ($plugin in @($pluginLock.plugins)) {
        [void]$packages.Add([pscustomobject]@{ Kind = 'plugin'; Order = [int]$plugin.installOrder; Spec = $plugin })
    }

    $ids = @($packages | ForEach-Object { [string]$_.Spec.id })
    if (@($ids | Sort-Object -Unique).Count -ne $ids.Count) {
        throw 'Duplicate package IDs exist across the lock files.'
    }
    $blockedIds = @($pluginLock.blocked | ForEach-Object { [string]$_.id })
    if (@($ids | Where-Object { $blockedIds -icontains $_ }).Count -gt 0) {
        throw 'A blocked plugin also appears in the installable lock set.'
    }

    $pluginOrders = @($pluginLock.plugins | ForEach-Object { [int]$_.installOrder } | Sort-Object)
    for ($index = 0; $index -lt $pluginOrders.Count; $index++) {
        if ($pluginOrders[$index] -ne ($index + 1)) {
            throw 'Plugin installOrder must be continuous and start at 1.'
        }
    }

    foreach ($package in @($packages)) {
        $spec = $package.Spec
        if ([string]$spec.id -notmatch '^[A-Za-z0-9._-]+$' -or
            [string]$spec.repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' -or
            [string]::IsNullOrWhiteSpace([string]$spec.tag) -or
            [string]::IsNullOrWhiteSpace([string]$spec.version)) {
            throw "Incomplete or unsafe package metadata: $($spec.id)"
        }
        $expectedReleaseUrl = 'https://github.com/' + [string]$spec.repo + '/releases/tag/' + [string]$spec.tag
        if ([string]$spec.releaseUrl -cne $expectedReleaseUrl) {
            throw "Release URL does not match the locked repo and tag: $($spec.id)"
        }
        $assetNames = @($spec.assets | ForEach-Object { [string]$_.name })
        if ($assetNames.Count -eq 0 -or @($assetNames | Sort-Object -Unique).Count -ne $assetNames.Count) {
            throw "Missing or duplicate assets in $($spec.id)"
        }
        $requiredAssets = if ($package.Kind -eq 'theme') { @('manifest.json', 'theme.css') } else { @('main.js', 'manifest.json') }
        foreach ($requiredAsset in $requiredAssets) {
            if ($assetNames -cnotcontains $requiredAsset) {
                throw "Required asset is missing in $($spec.id): $requiredAsset"
            }
        }
        foreach ($asset in @($spec.assets)) {
            Assert-AssetSpec -Spec $spec -Asset $asset
        }
    }

    if ($PackageId.Count -gt 0) {
        foreach ($requestedId in $PackageId) {
            if ($blockedIds -icontains $requestedId) {
                throw "Blocked plugin cannot be installed: $requestedId"
            }
            if ($ids -inotcontains $requestedId) {
                throw "Package ID is not locked: $requestedId"
            }
        }
        $packages = @($packages | Where-Object { $PackageId -icontains [string]$_.Spec.id })
    }

    $appExe = Join-Path $env:LOCALAPPDATA 'Programs\Obsidian\Obsidian.exe'
    if (-not (Test-Path -LiteralPath $appExe -PathType Leaf)) {
        throw 'Obsidian executable was not found; compatibility cannot be verified.'
    }
    $installedVersionText = (Get-Item -LiteralPath $appExe).VersionInfo.FileVersion
    $installedVersion = Get-CoreVersion $installedVersionText
    $requiredVersion = Get-CoreVersion ([string]$themeLock.minObsidianAppVersion)
    if ($installedVersion -lt $requiredVersion) {
        throw "Obsidian $installedVersionText is below the locked minimum $requiredVersion."
    }
    foreach ($package in @($packages)) {
        if ($null -eq $package.Spec.minAppVersion) {
            if (-not $AcceptUnknownCompatibility) {
                throw "$($package.Spec.id) has no locked minAppVersion. Re-run with -AcceptUnknownCompatibility after review."
            }
        }
        elseif ($installedVersion -lt (Get-CoreVersion ([string]$package.Spec.minAppVersion))) {
            throw "Obsidian $installedVersionText is below the package minimum for $($package.Spec.id)."
        }
    }

    $configurationEntries = @()
    if ($RestoreConfiguration) {
        $configurationArgs = @{
            VaultRoot = $VaultPath
            RequiredAppVersion = [string]$themeLock.minObsidianAppVersion
            PluginLock = $pluginLock
        }
        $configurationEntries = @(Get-ConfigurationSnapshotEntries @configurationArgs)
    }

    $stagingRoot = Join-Path $VaultPath (
        '99-系统与附件\download-cache\bootstrap-' + [guid]::NewGuid().ToString('N')
    )
    if (-not $VerifyOnly) {
        [System.IO.Directory]::CreateDirectory($stagingRoot) | Out-Null
        Assert-NoReparsePoint -Root $VaultPath -Path $stagingRoot
    }

    try {
        $results = @()
        foreach ($package in @($packages | Sort-Object Order, @{ Expression = { [string]$_.Spec.id } })) {
            $installArgs = @{
                VaultRoot = $VaultPath
                StagingRoot = $stagingRoot
                Kind = $package.Kind
                Spec = $package.Spec
                OnlyVerify = $VerifyOnly
                AllowUnknownCompatibility = $AcceptUnknownCompatibility
            }
            $results += Install-LockedPackage @installArgs
        }
        if ($RestoreConfiguration) {
            if ($VerifyOnly) {
                Test-ConfigurationTargets -Entries $configurationEntries
                $results += [pscustomobject]@{ Kind = 'configuration'; Id = 'obsidian-config'; Status = 'verified'; Changed = 0 }
            }
            else {
                $results += Restore-ConfigurationSnapshot -VaultRoot $VaultPath -StagingRoot $stagingRoot -Entries $configurationEntries
            }
        }
        $results | Format-Table -AutoSize
        if ($RestoreConfiguration) {
            Write-Host 'Locked assets and the allowlisted Obsidian configuration were verified. Obsidian Git remains disabled in the snapshot.'
        }
        else {
            Write-Host 'Community plugins were not enabled and Obsidian configuration was not modified.'
        }
    }
    finally {
        if (-not $VerifyOnly -and (Test-Path -LiteralPath $stagingRoot)) {
            Remove-StagingTree -VaultRoot $VaultPath -StagingRoot $stagingRoot
        }
    }
}
finally {
    if ($hasMutex) {
        [void]$mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
