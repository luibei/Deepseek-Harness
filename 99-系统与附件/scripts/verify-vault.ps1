#requires -Version 5.1

[CmdletBinding()]
param(
    [string]$VaultPath,
    [string]$BaselineManifestPath,
    [string]$ReportPath,
    [switch]$WarningsAsErrors
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:MaxTextFileBytes = 5MB
$script:Issues = New-Object System.Collections.ArrayList
$script:DependencyFailure = $false
$script:ExpectedYamlParserPath = '99-系统与附件/scripts/vendor/js-yaml/4.1.1/js-yaml.min.js'
$script:ExpectedYamlParserSize = 39513
$script:ExpectedYamlParserSha256 = '0de3dec92d20eab9e0b46a5d928cd45ec025d73e348ddf458dbfb01da00cb473'
$script:ExpectedYamlHelperSha256 = 'a68521e1951b4e4d7b527738c47058cf333843776b349c1c692acb788959d425'

function Add-Issue {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('error', 'warning')][string]$Level,
        [Parameter(Mandatory = $true)][string]$Rule,
        [string]$Path = '',
        [int]$Line = 0,
        [Parameter(Mandatory = $true)][string]$Message
    )

    [void]$script:Issues.Add([pscustomobject]@{
        level = $Level
        rule = $Rule
        path = $Path
        line = $Line
        message = $Message
    })
}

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

function Test-ReparsePointInPath {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-PathInsideRoot -Root $Root -Path $Path)) {
        return $true
    }
    $rootPath = Get-NormalizedPath $Root
    $targetPath = Get-NormalizedPath $Path
    $current = $rootPath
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
                return $true
            }
        }
    }
    return $false
}

function Convert-ToSlashPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    return $Path.Replace('\', '/')
}

function Test-ExcludedPath {
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [switch]$IsDirectory
    )

    $path = Convert-ToSlashPath $RelativePath
    while ($path.StartsWith('./', [System.StringComparison]::Ordinal)) {
        $path = $path.Substring(2)
    }
    $path = $path.TrimStart('/')
    $name = [System.IO.Path]::GetFileName($path)
    $segments = @($path.Split('/'))

    foreach ($prefix in @(
        '.git',
        '.claudian',
        '.obsidian/plugins',
        '.obsidian/themes',
        '.trash',
        '99-系统与附件/download-cache',
        '99-系统与附件/restore-test'
    )) {
        if (($path -ieq $prefix) -or $path.StartsWith($prefix + '/', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    if ($segments -icontains 'sessions') {
        return $true
    }
    if (-not $IsDirectory) {
        if ($name -like '.env*' -or $name -like '*.log' -or $name -ieq '.credentials.yaml') {
            return $true
        }
        if ($path -like '.obsidian/workspace*.json') {
            return $true
        }
        if ($path -like '99-系统与附件/automation/*.lock') {
            return $true
        }
    }
    return $false
}

function Assert-ExclusionContract {
    $excludedProbes = @(
        '.git/config',
        '.claudian/claudian-settings.json',
        '.obsidian/plugins/example/main.js',
        '.obsidian/themes/example/theme.css',
        '.obsidian/workspace.json',
        '.trash/deleted.md',
        '.env',
        'nested/.credentials.yaml',
        'nested/sessions/session.json',
        '99-系统与附件/automation/weekly.lock'
    )
    foreach ($probe in $excludedProbes) {
        if (-not (Test-ExcludedPath -RelativePath $probe)) {
            throw "Internal exclusion contract failed before Vault traversal: $probe"
        }
    }

    foreach ($probe in @('.gitignore', '.obsidian/app.json', '00-控制台/Dashboard.md')) {
        if (Test-ExcludedPath -RelativePath $probe) {
            throw "Internal exclusion contract rejected a safe path: $probe"
        }
    }
}

function Get-SafeVaultFiles {
    param([Parameter(Mandatory = $true)][string]$Root)

    $files = New-Object System.Collections.ArrayList
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($Root)

    while ($queue.Count -gt 0) {
        $directory = $queue.Dequeue()
        foreach ($item in @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)) {
            $relative = Get-RelativePathCompat -BasePath $Root -TargetPath $item.FullName
            $isDirectory = $item.PSIsContainer
            if (Test-ExcludedPath -RelativePath $relative -IsDirectory:$isDirectory) {
                continue
            }
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                Add-Issue -Level warning -Rule 'FS-REPARSE-SKIPPED' -Path (Convert-ToSlashPath $relative) -Message 'Reparse point was not traversed or opened.'
                continue
            }
            if ($isDirectory) {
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

function Read-JsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$DisplayPath
    )

    try {
        return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        Add-Issue -Level error -Rule 'JSON-PARSE' -Path $DisplayPath -Message 'JSON parsing failed.'
        return $null
    }
}

function Test-LockAsset {
    param(
        [Parameter(Mandatory = $true)]$Spec,
        [Parameter(Mandatory = $true)]$Asset,
        [Parameter(Mandatory = $true)][string]$LockPath
    )

    $name = [string]$Asset.name
    if ([string]::IsNullOrWhiteSpace($name) -or [System.IO.Path]::GetFileName($name) -cne $name) {
        Add-Issue -Level error -Rule 'LOCK-ASSET-NAME' -Path $LockPath -Message "Unsafe asset name in package $($Spec.id)."
    }
    if ([int64]$Asset.size -le 0 -or [int64]$Asset.size -gt 50MB) {
        Add-Issue -Level error -Rule 'LOCK-ASSET-SIZE' -Path $LockPath -Message "Invalid asset size in package $($Spec.id)."
    }
    if ([string]$Asset.sha256 -notmatch '^[a-fA-F0-9]{64}$') {
        Add-Issue -Level error -Rule 'LOCK-ASSET-HASH' -Path $LockPath -Message "Invalid SHA-256 in package $($Spec.id)."
    }

    try {
        $uri = New-Object System.Uri([string]$Asset.url)
        $expectedPath = '/' + [string]$Spec.repo + '/releases/download/' +
            [uri]::EscapeDataString([string]$Spec.tag) + '/' + [uri]::EscapeDataString($name)
        if (($uri.Scheme -ne 'https') -or ($uri.DnsSafeHost -ine 'github.com') -or
            ($uri.AbsolutePath -cne $expectedPath) -or
            (-not [string]::IsNullOrEmpty($uri.Query)) -or
            (-not [string]::IsNullOrEmpty($uri.Fragment))) {
            Add-Issue -Level error -Rule 'LOCK-ASSET-URL' -Path $LockPath -Message "Asset URL is not derived from the locked repo/tag/name for $($Spec.id)."
        }
    }
    catch {
        Add-Issue -Level error -Rule 'LOCK-ASSET-URL' -Path $LockPath -Message "Asset URL is invalid for $($Spec.id)."
    }
}

function Test-ObsidianLocks {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)]$ThemeLock,
        [Parameter(Mandatory = $true)]$PluginLock
    )

    if (($null -eq $ThemeLock) -or ($null -eq $PluginLock)) {
        return
    }
    foreach ($entry in @(
        @{ Object = $ThemeLock; Path = 'obsidian-theme.lock.json' },
        @{ Object = $PluginLock; Path = 'obsidian-plugins.lock.json' }
    )) {
        if ([int]$entry.Object.schemaVersion -ne 1 -or [string]$entry.Object.hashAlgorithm -cne 'sha256') {
            Add-Issue -Level error -Rule 'LOCK-SCHEMA' -Path $entry.Path -Message 'Unsupported lock schema or hash algorithm.'
        }
    }
    if ([string]$ThemeLock.minObsidianAppVersion -cne [string]$PluginLock.minObsidianAppVersion) {
        Add-Issue -Level error -Rule 'LOCK-APP-VERSION' -Path 'obsidian-plugins.lock.json' -Message 'Theme and plugin locks target different Obsidian App versions.'
    }

    $allIds = New-Object System.Collections.ArrayList
    foreach ($theme in @($ThemeLock.themes)) {
        $themeId = [string]$theme.id
        [void]$allIds.Add($themeId)
        if ($themeId -notmatch '^[A-Za-z0-9._-]+$') {
            Add-Issue -Level error -Rule 'LOCK-ID-UNSAFE' -Path 'obsidian-theme.lock.json' -Message 'Theme ID is not a safe path segment.'
        }
        if ([string]$theme.repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') {
            Add-Issue -Level error -Rule 'LOCK-REPO-UNSAFE' -Path 'obsidian-theme.lock.json' -Message "Repository is invalid for $themeId."
        }
        $assetNames = @($theme.assets | ForEach-Object { [string]$_.name })
        foreach ($requiredAsset in @('manifest.json', 'theme.css')) {
            if ($assetNames -cnotcontains $requiredAsset) {
                Add-Issue -Level error -Rule 'LOCK-ASSET-REQUIRED' -Path 'obsidian-theme.lock.json' -Message "Required theme asset is missing for $($themeId): $requiredAsset."
            }
        }
        $expectedReleaseUrl = 'https://github.com/' + [string]$theme.repo + '/releases/tag/' + [string]$theme.tag
        if ([string]$theme.releaseUrl -cne $expectedReleaseUrl) {
            Add-Issue -Level error -Rule 'LOCK-RELEASE-URL' -Path 'obsidian-theme.lock.json' -Message "Release URL is invalid for $themeId."
        }
        if ($assetNames.Count -eq 0 -or @($assetNames | Sort-Object -Unique).Count -ne $assetNames.Count) {
            Add-Issue -Level error -Rule 'LOCK-ASSET-DUPLICATE' -Path 'obsidian-theme.lock.json' -Message "Missing or duplicate assets in $($theme.id)."
        }
        foreach ($asset in @($theme.assets)) {
            Test-LockAsset -Spec $theme -Asset $asset -LockPath 'obsidian-theme.lock.json'
        }
    }

    $orders = @()
    foreach ($plugin in @($PluginLock.plugins)) {
        $pluginId = [string]$plugin.id
        [void]$allIds.Add($pluginId)
        if ($pluginId -notmatch '^[A-Za-z0-9._-]+$') {
            Add-Issue -Level error -Rule 'LOCK-ID-UNSAFE' -Path 'obsidian-plugins.lock.json' -Message 'Plugin ID is not a safe path segment.'
        }
        if ([string]$plugin.repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') {
            Add-Issue -Level error -Rule 'LOCK-REPO-UNSAFE' -Path 'obsidian-plugins.lock.json' -Message "Repository is invalid for $pluginId."
        }
        $orders += [int]$plugin.installOrder
        $assetNames = @($plugin.assets | ForEach-Object { [string]$_.name })
        foreach ($requiredAsset in @('main.js', 'manifest.json')) {
            if ($assetNames -cnotcontains $requiredAsset) {
                Add-Issue -Level error -Rule 'LOCK-ASSET-REQUIRED' -Path 'obsidian-plugins.lock.json' -Message "Required plugin asset is missing for $($pluginId): $requiredAsset."
            }
        }
        $expectedReleaseUrl = 'https://github.com/' + [string]$plugin.repo + '/releases/tag/' + [string]$plugin.tag
        if ([string]$plugin.releaseUrl -cne $expectedReleaseUrl) {
            Add-Issue -Level error -Rule 'LOCK-RELEASE-URL' -Path 'obsidian-plugins.lock.json' -Message "Release URL is invalid for $pluginId."
        }
        if ($assetNames.Count -eq 0 -or @($assetNames | Sort-Object -Unique).Count -ne $assetNames.Count) {
            Add-Issue -Level error -Rule 'LOCK-ASSET-DUPLICATE' -Path 'obsidian-plugins.lock.json' -Message "Missing or duplicate assets in $($plugin.id)."
        }
        foreach ($asset in @($plugin.assets)) {
            Test-LockAsset -Spec $plugin -Asset $asset -LockPath 'obsidian-plugins.lock.json'
        }
        if (($null -eq $plugin.minAppVersion) -and [string]::IsNullOrWhiteSpace([string]$plugin.compatibilityException)) {
            Add-Issue -Level error -Rule 'LOCK-COMPATIBILITY' -Path 'obsidian-plugins.lock.json' -Message "Unknown compatibility has no explicit exception for $($plugin.id)."
        }
    }

    if (@($allIds | Sort-Object -Unique).Count -ne $allIds.Count) {
        Add-Issue -Level error -Rule 'LOCK-ID-DUPLICATE' -Path 'obsidian-plugins.lock.json' -Message 'Duplicate IDs exist across theme and plugin locks.'
    }
    $sortedOrders = @($orders | Sort-Object)
    for ($index = 0; $index -lt $sortedOrders.Count; $index++) {
        if ($sortedOrders[$index] -ne ($index + 1)) {
            Add-Issue -Level error -Rule 'LOCK-INSTALL-ORDER' -Path 'obsidian-plugins.lock.json' -Message 'Plugin installOrder must be continuous and start at 1.'
            break
        }
    }
    $blockedIds = @($PluginLock.blocked | ForEach-Object { [string]$_.id })
    foreach ($blocked in @($PluginLock.blocked)) {
        $blockedId = [string]$blocked.id
        if ($blockedId -notmatch '^[A-Za-z0-9._-]+$' -or
            [string]::IsNullOrWhiteSpace([string]$blocked.version) -or
            [string]$blocked.mainJsSha256 -notmatch '^[a-fA-F0-9]{64}$' -or
            [string]::IsNullOrWhiteSpace([string]$blocked.reason)) {
            Add-Issue -Level error -Rule 'LOCK-BLOCKED-INVALID' -Path 'obsidian-plugins.lock.json' -Message 'Blocked plugin metadata is incomplete or unsafe.'
            continue
        }
        $blockedRoot = Join-Path (Join-Path $Root '.obsidian\plugins') $blockedId
        $blockedMain = Join-Path $blockedRoot 'main.js'
        if (Test-Path -LiteralPath $blockedMain -PathType Leaf) {
            if ((Test-ReparsePointInPath -Root $Root -Path $blockedMain) -or
                (Get-FileSha256 $blockedMain) -ne ([string]$blocked.mainJsSha256).ToLowerInvariant()) {
                Add-Issue -Level error -Rule 'LOCK-BLOCKED-HASH' -Path ".obsidian/plugins/$blockedId/main.js" -Message 'Installed blocked plugin does not match the audited hash.'
            }
        }
        $blockedManifest = Join-Path $blockedRoot 'manifest.json'
        if (Test-Path -LiteralPath $blockedManifest -PathType Leaf) {
            $manifest = Read-JsonFile -Path $blockedManifest -DisplayPath ".obsidian/plugins/$blockedId/manifest.json"
            if (($null -ne $manifest) -and [string]$manifest.version -cne [string]$blocked.version) {
                Add-Issue -Level error -Rule 'LOCK-BLOCKED-VERSION' -Path ".obsidian/plugins/$blockedId/manifest.json" -Message 'Installed blocked plugin version differs from the audited lock.'
            }
        }
    }
    foreach ($id in @($allIds)) {
        if ($blockedIds -icontains $id) {
            Add-Issue -Level error -Rule 'LOCK-BLOCKED-OVERLAP' -Path 'obsidian-plugins.lock.json' -Message "Blocked plugin is also installable: $id."
        }
    }

    foreach ($package in @($ThemeLock.themes) + @($PluginLock.plugins)) {
        $packageId = [string]$package.id
        if ($packageId -notmatch '^[A-Za-z0-9._-]+$') {
            continue
        }
        $kind = if (@($ThemeLock.themes | Where-Object { [string]$_.id -ceq [string]$package.id }).Count -gt 0) { 'themes' } else { 'plugins' }
        $destination = Join-Path (Join-Path (Join-Path $Root '.obsidian') $kind) $packageId
        if ((-not (Test-PathInsideRoot -Root $Root -Path $destination)) -or
            (Test-ReparsePointInPath -Root $Root -Path $destination)) {
            Add-Issue -Level error -Rule 'LOCK-DESTINATION-UNSAFE' -Path "obsidian-$kind.lock.json" -Message "Install destination is unsafe for $packageId."
            continue
        }
        foreach ($asset in @($package.assets)) {
            $assetName = [string]$asset.name
            if ([string]::IsNullOrWhiteSpace($assetName) -or
                [System.IO.Path]::GetFileName($assetName) -cne $assetName -or
                $assetName.Contains('/') -or $assetName.Contains('\')) {
                continue
            }
            $target = Join-Path $destination $assetName
            if (-not (Test-PathInsideRoot -Root $Root -Path $target)) {
                Add-Issue -Level error -Rule 'LOCK-ASSET-PATH-UNSAFE' -Path "obsidian-$kind.lock.json" -Message "Asset path escapes the Vault for $packageId."
                continue
            }
            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                Add-Issue -Level warning -Rule 'LOCK-ASSET-NOT-INSTALLED' -Path (Convert-ToSlashPath (Get-RelativePathCompat -BasePath $Root -TargetPath $target)) -Message 'Locked asset is not installed yet.'
                continue
            }
            $item = Get-Item -LiteralPath $target -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                Add-Issue -Level error -Rule 'LOCK-ASSET-REPARSE' -Path (Convert-ToSlashPath (Get-RelativePathCompat -BasePath $Root -TargetPath $target)) -Message 'Installed asset is a reparse point.'
                continue
            }
            if ([int64]$item.Length -ne [int64]$asset.size -or (Get-FileSha256 $target) -ne ([string]$asset.sha256).ToLowerInvariant()) {
                Add-Issue -Level error -Rule 'LOCK-ASSET-CHANGED' -Path (Convert-ToSlashPath (Get-RelativePathCompat -BasePath $Root -TargetPath $target)) -Message 'Installed asset does not match its lock.'
            }
        }
    }
}

function Test-SensitiveContent {
    param(
        [Parameter(Mandatory = $true)][System.IO.FileInfo[]]$Files,
        [Parameter(Mandatory = $true)][string]$Root
    )

    $rules = @(
        @{ Id = 'SECRET-PRIVATE-KEY'; Pattern = '-----BEGIN (?:RSA |OPENSSH |EC |DSA )?PRIVATE KEY-----' },
        @{ Id = 'SECRET-OPENAI-LIKE'; Pattern = '(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{16,}' },
        @{ Id = 'SECRET-GITHUB'; Pattern = '(?<![A-Za-z0-9_])gh[pousr]_[A-Za-z0-9]{20,}' },
        @{ Id = 'SECRET-GITHUB-FINE-GRAINED'; Pattern = '(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{20,}' },
        @{ Id = 'SECRET-AWS'; Pattern = '(?<![A-Z0-9])AKIA[0-9A-Z]{16}(?![A-Z0-9])' },
        @{ Id = 'SECRET-NPM'; Pattern = '(?<![A-Za-z0-9_])npm_[A-Za-z0-9]{20,}' },
        @{ Id = 'SECRET-SLACK'; Pattern = '(?<![A-Za-z0-9_-])xox[baprs]-[A-Za-z0-9-]{16,}' },
        @{ Id = 'SECRET-GOOGLE'; Pattern = '(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{30,}' },
        @{ Id = 'SECRET-URL-CREDENTIALS'; Pattern = '(?i)https?://[^/\s:@]+:[^@\s/]+@' },
        @{ Id = 'SECRET-JSON-ASSIGNMENT'; Pattern = '(?i)^\s*["'']?(?:api[_-]?key|access[_-]?token|secret|password|authorization)["'']?\s*:\s*["''](?!\s*(?:redacted|placeholder|example|none|null|empty|<[^>]+>)["'']?\s*[,}]?\s*$)[^"'']{8,}["'']' },
        @{ Id = 'SECRET-ASSIGNMENT'; Pattern = '(?i)^\s*(?:api[_-]?key|access[_-]?token|secret|password|authorization)\s*[:=]\s*["'']?(?!\s*(?:redacted|placeholder|example|none|null|empty|<[^>]+>)\s*$)\S{8,}' },
        @{ Id = 'SECRET-ENV'; Pattern = '(?i)^\s*(?:OPENAI|ANTHROPIC|DEEPSEEK|GITHUB|AWS)[A-Z0-9_]*(?:KEY|TOKEN|SECRET)\s*=\s*(?!\s*(?:redacted|placeholder|example|none|null|<[^>]+>)\s*$)\S{8,}' }
    )
    $extensions = @(
        '.md', '.json', '.yaml', '.yml', '.base', '.ps1', '.psm1', '.psd1',
        '.js', '.mjs', '.cjs', '.ts', '.tsx', '.jsx', '.css', '.txt', '.toml',
        '.ini', '.conf', '.config', '.properties', '.xml', '.sh', '.cmd', '.bat'
    )
    $knownExtensionless = @('Dockerfile', 'Makefile', '.npmrc', '.netrc')

    foreach ($file in $Files) {
        $isTextCandidate = ($extensions -icontains $file.Extension) -or ($knownExtensionless -icontains $file.Name)
        if (-not $isTextCandidate) {
            continue
        }
        $relative = Convert-ToSlashPath (Get-RelativePathCompat -BasePath $Root -TargetPath $file.FullName)
        if ($file.Length -gt $script:MaxTextFileBytes) {
            Add-Issue -Level warning -Rule 'SECRET-SCAN-SKIPPED-LARGE' -Path $relative -Message 'Text-like file exceeds the sensitive scan size limit.'
            continue
        }
        $lineNumber = 0
        foreach ($line in @(Get-Content -LiteralPath $file.FullName -Encoding UTF8)) {
            $lineNumber++
            foreach ($rule in $rules) {
                if ($line -match $rule.Pattern) {
                    Add-Issue -Level error -Rule $rule.Id -Path $relative -Line $lineNumber -Message 'Potential secret detected; matched value is intentionally suppressed.'
                }
            }
        }
    }
}

function Invoke-YamlValidation {
    param(
        [Parameter(Mandatory = $true)][System.IO.FileInfo[]]$Files,
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$ScriptRoot
    )

    $dependencyLockPath = Join-Path $Root 'script-dependencies.lock.json'
    $dependencyLock = Read-JsonFile -Path $dependencyLockPath -DisplayPath 'script-dependencies.lock.json'
    if ($null -eq $dependencyLock) {
        $script:DependencyFailure = $true
        return @()
    }
    $dependency = @($dependencyLock.dependencies | Where-Object { [string]$_.id -ceq 'js-yaml' })
    if ([int]$dependencyLock.schemaVersion -ne 1 -or
        [string]$dependencyLock.hashAlgorithm -cne 'sha256' -or
        $dependency.Count -ne 1 -or
        [string]$dependency[0].version -cne '4.1.1') {
        Add-Issue -Level error -Rule 'YAML-PARSER-LOCK' -Path 'script-dependencies.lock.json' -Message 'Exactly one js-yaml dependency must be locked.'
        $script:DependencyFailure = $true
        return @()
    }

    $parserAsset = @($dependency[0].assets | Where-Object { [string]$_.name -ceq 'js-yaml.min.js' })
    if ($parserAsset.Count -ne 1) {
        Add-Issue -Level error -Rule 'YAML-PARSER-LOCK' -Path 'script-dependencies.lock.json' -Message 'The js-yaml parser asset is missing from the dependency lock.'
        $script:DependencyFailure = $true
        return @()
    }
    $lockedParserPath = Convert-ToSlashPath ([string]$parserAsset[0].path)
    if ($lockedParserPath -cne $script:ExpectedYamlParserPath -or
        [int64]$parserAsset[0].size -ne $script:ExpectedYamlParserSize -or
        ([string]$parserAsset[0].sha256).ToLowerInvariant() -cne $script:ExpectedYamlParserSha256) {
        Add-Issue -Level error -Rule 'YAML-PARSER-LOCK' -Path 'script-dependencies.lock.json' -Message 'The executable parser entry differs from the reviewed pin.'
        $script:DependencyFailure = $true
        return @()
    }

    $parserPath = Get-NormalizedPath (Join-Path $Root $script:ExpectedYamlParserPath)
    if ((-not (Test-PathInsideRoot -Root $Root -Path $parserPath)) -or
        (Test-ReparsePointInPath -Root $Root -Path $parserPath) -or
        (-not (Test-Path -LiteralPath $parserPath -PathType Leaf)) -or
        [int64](Get-Item -LiteralPath $parserPath -Force).Length -ne $script:ExpectedYamlParserSize -or
        (Get-FileSha256 $parserPath) -ne $script:ExpectedYamlParserSha256) {
        Add-Issue -Level error -Rule 'YAML-PARSER-INTEGRITY' -Path $script:ExpectedYamlParserPath -Message 'Pinned YAML parser is missing, redirected or changed.'
        $script:DependencyFailure = $true
        return @()
    }

    $expectedScriptRoot = Get-NormalizedPath (Join-Path $Root '99-系统与附件\scripts')
    $actualScriptRoot = Get-NormalizedPath $ScriptRoot
    $helperPath = Get-NormalizedPath (Join-Path $actualScriptRoot 'verify-yaml.cjs')
    if ($actualScriptRoot -cne $expectedScriptRoot -or
        (-not (Test-PathInsideRoot -Root $Root -Path $helperPath)) -or
        (Test-ReparsePointInPath -Root $Root -Path $helperPath) -or
        (-not (Test-Path -LiteralPath $helperPath -PathType Leaf)) -or
        (Get-FileSha256 $helperPath) -ne $script:ExpectedYamlHelperSha256) {
        Add-Issue -Level error -Rule 'YAML-HELPER-MISSING' -Path '99-系统与附件/scripts/verify-yaml.cjs' -Message 'YAML validation helper is missing.'
        $script:DependencyFailure = $true
        return @()
    }
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($null -eq $node) {
        Add-Issue -Level error -Rule 'YAML-NODE-MISSING' -Message 'Node.js is required to run the pinned YAML parser.'
        $script:DependencyFailure = $true
        return @()
    }

    $request = @()
    foreach ($file in $Files) {
        if ($file.Length -gt $script:MaxTextFileBytes) {
            Add-Issue -Level error -Rule 'YAML-FILE-SIZE' -Path (Convert-ToSlashPath (Get-RelativePathCompat -BasePath $Root -TargetPath $file.FullName)) -Message 'YAML-bearing file exceeds the verification size limit.'
            continue
        }
        $kind = if ($file.Extension -ieq '.md') { 'markdown' } else { 'yaml' }
        $request += [pscustomobject]@{
            path = $file.FullName
            displayPath = Convert-ToSlashPath (Get-RelativePathCompat -BasePath $Root -TargetPath $file.FullName)
            kind = $kind
        }
    }

    $tempFolder = Get-NormalizedPath (Join-Path $Root '99-系统与附件\download-cache')
    if ((-not (Test-PathInsideRoot -Root $Root -Path $tempFolder)) -or
        (Test-ReparsePointInPath -Root $Root -Path $tempFolder)) {
        Add-Issue -Level error -Rule 'YAML-TEMP-UNSAFE' -Path '99-系统与附件/download-cache' -Message 'YAML temporary directory resolves outside the Vault or through a reparse point.'
        $script:DependencyFailure = $true
        return @()
    }
    [System.IO.Directory]::CreateDirectory($tempFolder) | Out-Null
    if (Test-ReparsePointInPath -Root $Root -Path $tempFolder) {
        Add-Issue -Level error -Rule 'YAML-TEMP-UNSAFE' -Path '99-系统与附件/download-cache' -Message 'YAML temporary directory became a reparse point.'
        $script:DependencyFailure = $true
        return @()
    }
    $requestPath = Join-Path $tempFolder ('verify-yaml-' + [guid]::NewGuid().ToString('N') + '.json')
    [System.IO.File]::WriteAllText($requestPath, ($request | ConvertTo-Json -Depth 5), $script:Utf8NoBom)
    try {
        $output = & $node.Source --disable-proto=delete $helperPath $parserPath $requestPath 2>&1
        if ($LASTEXITCODE -ne 0) {
            Add-Issue -Level error -Rule 'YAML-PARSER-EXECUTION' -Message 'Pinned YAML parser execution failed.'
            $script:DependencyFailure = $true
            return @()
        }
        try {
            return @((($output -join [Environment]::NewLine) | ConvertFrom-Json))
        }
        catch {
            Add-Issue -Level error -Rule 'YAML-PARSER-OUTPUT' -Message 'Pinned YAML parser returned invalid output.'
            $script:DependencyFailure = $true
            return @()
        }
    }
    finally {
        if (Test-Path -LiteralPath $requestPath -PathType Leaf) {
            [System.IO.File]::Delete($requestPath)
        }
    }
}

function Test-FrontmatterContracts {
    param([Parameter(Mandatory = $true)]$YamlResults)

    $required = @(
        'id', 'type', 'status', 'area', 'source_kind', 'source_url',
        'observed_at', 'source_sha', 'source_version', 'runtime_package',
        'runtime_version', 'platform', 'profile', 'risk', 'review_status',
        'created', 'updated'
    )
    $ids = @{}

    foreach ($result in @($YamlResults)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$result.error)) {
            Add-Issue -Level error -Rule 'YAML-PARSE' -Path ([string]$result.path) -Line ([int]$result.line) -Message 'YAML parsing failed; parser details are intentionally suppressed from the report.'
            continue
        }
        if ([string]$result.kind -ne 'markdown') {
            continue
        }

        $path = [string]$result.path
        $frontmatterOptional = $path -ieq 'README.md' -or
            $path -ieq '90-模板/记录接口说明.md' -or
            $path.StartsWith('99-系统与附件/审计/quickadd-smoke/', [System.StringComparison]::OrdinalIgnoreCase) -or
            $path.StartsWith('99-系统与附件/原始文件/', [System.StringComparison]::OrdinalIgnoreCase)
        if (-not [bool]$result.hasDocument) {
            if (-not $frontmatterOptional) {
                Add-Issue -Level error -Rule 'FRONTMATTER-MISSING' -Path $path -Message 'Managed Markdown must define the standard Properties frontmatter.'
            }
            continue
        }
        if ($frontmatterOptional) {
            continue
        }

        $properties = @($result.data.PSObject.Properties.Name)
        foreach ($property in $required) {
            if ($properties -inotcontains $property) {
                Add-Issue -Level error -Rule 'FRONTMATTER-REQUIRED' -Path $path -Message "Required property is missing: $property."
            }
        }
        if ($properties -notcontains 'id') {
            continue
        }

        $id = [string]$result.data.id
        $isTemplate = $path.StartsWith('90-模板/', [System.StringComparison]::OrdinalIgnoreCase)
        if ([string]::IsNullOrWhiteSpace($id)) {
            Add-Issue -Level error -Rule 'FRONTMATTER-ID-EMPTY' -Path $path -Message 'ID must not be empty.'
        }
        elseif ((-not $isTemplate) -and $ids.ContainsKey($id.ToLowerInvariant())) {
            Add-Issue -Level error -Rule 'FRONTMATTER-ID-DUPLICATE' -Path $path -Message "Duplicate ID also appears in $($ids[$id.ToLowerInvariant()])."
        }
        elseif (-not $isTemplate) {
            $ids[$id.ToLowerInvariant()] = $path
        }

        $type = [string]$result.data.type
        $patterns = @{
            requirement = '^REQ-\d{8}-\d{4}(?:\d{2})?$'
            adr = '^ADR-\d{8}-\d{4}(?:\d{2})?$'
            experiment = '^EXP-\d{8}-\d{4}(?:\d{2})?$'
            issue = '^ISS-\d{8}-\d{4}(?:\d{2})?$'
            plugin_audit = '^PLG-[A-Za-z0-9._-]+-[A-Za-z0-9._-]+$'
        }
        if ((-not $isTemplate) -and $patterns.ContainsKey($type) -and $id -notmatch $patterns[$type]) {
            Add-Issue -Level error -Rule 'FRONTMATTER-ID-FORMAT' -Path $path -Message "ID does not match the contract for type $type."
        }
        elseif ((-not $isTemplate) -and $type -in @('requirement', 'adr', 'experiment', 'issue') -and
            $id -match '^(?:REQ|ADR|EXP|ISS)-\d{8}-\d{4}$') {
            Add-Issue -Level warning -Rule 'FRONTMATTER-ID-LEGACY-MINUTE' -Path $path -Message 'Legacy minute-resolution ID retained; new records use seconds.'
        }
    }
}

function Test-VaultConfiguration {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)]$PluginLock
    )

    $corePath = Join-Path $Root '.obsidian\core-plugins.json'
    $communityPath = Join-Path $Root '.obsidian\community-plugins.json'
    $core = Read-JsonFile -Path $corePath -DisplayPath '.obsidian/core-plugins.json'
    $community = Read-JsonFile -Path $communityPath -DisplayPath '.obsidian/community-plugins.json'
    if ($null -ne $core) {
        if ([bool]$core.sync) {
            Add-Issue -Level error -Rule 'OBSIDIAN-SYNC-ENABLED' -Path '.obsidian/core-plugins.json' -Message 'Core Obsidian Sync must remain disabled.'
        }
        foreach ($requiredCore in @('bases', 'workspaces', 'properties')) {
            if (-not [bool]$core.$requiredCore) {
                Add-Issue -Level error -Rule 'OBSIDIAN-CORE-MISSING' -Path '.obsidian/core-plugins.json' -Message "Required core plugin is disabled: $requiredCore."
            }
        }
    }
    if ($null -ne $community) {
        $enabled = @($community | ForEach-Object { [string]$_ })
        $allowed = @($PluginLock.plugins | ForEach-Object { [string]$_.id })
        $blocked = @($PluginLock.blocked | ForEach-Object { [string]$_.id })
        foreach ($id in $enabled) {
            if ($blocked -icontains $id) {
                Add-Issue -Level error -Rule 'CLAUDIAN-ENABLED' -Path '.obsidian/community-plugins.json' -Message 'A blocked community plugin is enabled pending its ADR.'
            }
            elseif ($allowed -inotcontains $id) {
                Add-Issue -Level error -Rule 'OBSIDIAN-PLUGIN-NOT-LOCKED' -Path '.obsidian/community-plugins.json' -Message "Enabled community plugin is not in the lock allowlist: $id."
            }
        }
    }
}

function Test-ObsidianConfigSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)]$ThemeLock,
        [Parameter(Mandatory = $true)]$PluginLock
    )

    $manifestRelative = '99-系统与附件/脱敏配置/obsidian-config.lock.json'
    $snapshotRootRelative = '99-系统与附件/脱敏配置/obsidian'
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

    $manifestPath = Get-NormalizedPath (Join-Path $Root $manifestRelative)
    if ((-not (Test-PathInsideRoot -Root $Root -Path $manifestPath)) -or
        (Test-ReparsePointInPath -Root $Root -Path $manifestPath) -or
        (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf))) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-MANIFEST' -Path $manifestRelative -Message 'Configuration snapshot manifest is missing or unsafe.'
        return
    }
    $manifest = Read-JsonFile -Path $manifestPath -DisplayPath $manifestRelative
    if ($null -eq $manifest) {
        return
    }
    if ([int]$manifest.schemaVersion -ne 1 -or
        [string]$manifest.hashAlgorithm -cne 'sha256' -or
        [string]$manifest.snapshotRoot -cne $snapshotRootRelative -or
        [string]$manifest.targetAppVersion -cne [string]$ThemeLock.minObsidianAppVersion) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-SCHEMA' -Path $manifestRelative -Message 'Configuration snapshot schema, root or target App version is invalid.'
        return
    }

    $snapshotRoot = Get-NormalizedPath (Join-Path $Root $snapshotRootRelative)
    if ((-not (Test-PathInsideRoot -Root $Root -Path $snapshotRoot)) -or
        (Test-ReparsePointInPath -Root $Root -Path $snapshotRoot) -or
        (-not (Test-Path -LiteralPath $snapshotRoot -PathType Container))) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-ROOT' -Path $snapshotRootRelative -Message 'Configuration snapshot root is missing or unsafe.'
        return
    }

    $seenSources = @{}
    $seenTargets = @{}
    $values = @{}
    $sourcePaths = @{}
    foreach ($entry in @($manifest.files)) {
        $source = Convert-ToSlashPath ([string]$entry.source)
        $target = Convert-ToSlashPath ([string]$entry.target)
        if (-not $expected.ContainsKey($source) -or [string]$expected[$source] -cne $target) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-ALLOWLIST' -Path $manifestRelative -Message "Unapproved source/target mapping: $source."
            continue
        }
        if ($seenSources.ContainsKey($source) -or $seenTargets.ContainsKey($target)) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-DUPLICATE' -Path $manifestRelative -Message "Duplicate configuration mapping: $source."
            continue
        }
        $seenSources[$source] = $true
        $seenTargets[$target] = $true

        $sourcePath = Get-NormalizedPath (Join-Path $snapshotRoot $source.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
        if ((-not (Test-PathInsideRoot -Root $snapshotRoot -Path $sourcePath)) -or
            (Test-ReparsePointInPath -Root $snapshotRoot -Path $sourcePath) -or
            (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf))) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-FILE' -Path "$snapshotRootRelative/$source" -Message 'Snapshot file is missing or unsafe.'
            continue
        }
        $item = Get-Item -LiteralPath $sourcePath -Force
        if ([int64]$entry.size -le 0 -or
            [int64]$item.Length -ne [int64]$entry.size -or
            [string]$entry.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or
            (Get-FileSha256 $sourcePath) -ne ([string]$entry.sha256).ToLowerInvariant()) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-INTEGRITY' -Path "$snapshotRootRelative/$source" -Message 'Snapshot size or SHA-256 differs from its manifest.'
            continue
        }
        $sourcePaths[$target] = $sourcePath
        if ([System.IO.Path]::GetExtension($sourcePath) -ieq '.json') {
            $values[$target] = Read-JsonFile -Path $sourcePath -DisplayPath "$snapshotRootRelative/$source"
        }
    }

    foreach ($source in $expected.Keys) {
        if (-not $seenSources.ContainsKey($source)) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-MISSING' -Path $manifestRelative -Message "Required snapshot mapping is missing: $source."
        }
    }
    if ($seenSources.Count -ne $expected.Count) {
        return
    }

    $core = $values['.obsidian/core-plugins.json']
    if ($null -ne $core) {
        foreach ($requiredCore in @('bases', 'workspaces', 'properties')) {
            if (-not [bool]$core.$requiredCore) {
                Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-CORE' -Path "$snapshotRootRelative/core-plugins.json" -Message "Required core plugin is disabled in the snapshot: $requiredCore."
            }
        }
        if ([bool]$core.sync -or [bool]$core.publish) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-CORE' -Path "$snapshotRootRelative/core-plugins.json" -Message 'Sync and Publish must remain disabled in the snapshot.'
        }
    }

    $community = @($values['.obsidian/community-plugins.json'] | ForEach-Object { [string]$_ })
    $expectedEnabled = @('obsidian-minimal-settings', 'obsidian-style-settings', 'templater-obsidian', 'quickadd', 'homepage')
    if ($community.Count -ne $expectedEnabled.Count -or
        @($community | Where-Object { $expectedEnabled -inotcontains $_ }).Count -gt 0 -or
        @($expectedEnabled | Where-Object { $community -inotcontains $_ }).Count -gt 0) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-COMMUNITY' -Path "$snapshotRootRelative/community-plugins.json" -Message 'Enabled community plugin snapshot differs from the approved first-stage set.'
    }
    $lockedPluginIds = @($PluginLock.plugins | ForEach-Object { [string]$_.id })
    $blockedPluginIds = @($PluginLock.blocked | ForEach-Object { [string]$_.id })
    if (@($community | Where-Object { $lockedPluginIds -inotcontains $_ -or $blockedPluginIds -icontains $_ }).Count -gt 0) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-COMMUNITY' -Path "$snapshotRootRelative/community-plugins.json" -Message 'Snapshot enables an unlocked or blocked community plugin.'
    }

    $quickAdd = $values['.obsidian/plugins/quickadd/data.json']
    if ($null -ne $quickAdd) {
        $allowedTopLevel = @('choices', 'templateFolderPaths', 'templateFolderLauncherRow', 'disableOnlineFeatures', 'enableUriCallbacks', 'enableRibbonIcon', 'globalVariables', 'version')
        $actualTopLevel = @($quickAdd.PSObject.Properties.Name)
        if (@($actualTopLevel | Where-Object { $allowedTopLevel -cnotcontains $_ }).Count -gt 0 -or
            -not [bool]$quickAdd.disableOnlineFeatures -or [bool]$quickAdd.enableUriCallbacks -or
            @($quickAdd.globalVariables.PSObject.Properties).Count -ne 0 -or @($quickAdd.choices).Count -ne 4) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-QUICKADD' -Path "$snapshotRootRelative/plugins/quickadd/data.json" -Message 'QuickAdd snapshot contains unapproved capabilities or state.'
        }
        $choiceContract = @{
            '新建需求' = @('90-模板/需求模板.md', '01-产品与需求', 'REQ-{{DATE:YYYYMMDD-HHmmss}}')
            '新建 ADR' = @('90-模板/ADR模板.md', '04-定制设计', 'ADR-{{DATE:YYYYMMDD-HHmmss}}')
            '新建实验' = @('90-模板/实验模板.md', '06-实验评测', 'EXP-{{DATE:YYYYMMDD-HHmmss}}')
            '新建 Issue' = @('90-模板/Issue模板.md', '07-开发记录', 'ISS-{{DATE:YYYYMMDD-HHmmss}}')
        }
        foreach ($choice in @($quickAdd.choices)) {
            $name = [string]$choice.name
            if (-not $choiceContract.ContainsKey($name) -or [string]$choice.type -cne 'Template' -or
                -not [bool]$choice.command -or [string]$choice.templatePath -cne $choiceContract[$name][0] -or
                [string]$choice.folder.folders[0] -cne $choiceContract[$name][1] -or
                [string]$choice.fileNameFormat.format -cne $choiceContract[$name][2]) {
                Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-QUICKADD' -Path "$snapshotRootRelative/plugins/quickadd/data.json" -Message "QuickAdd choice violates the allowlist contract: $name."
            }
        }
    }

    $templater = $values['.obsidian/plugins/templater-obsidian/data.json']
    if (($null -ne $templater) -and (
        [string]$templater.templates_folder -cne '90-模板' -or
        -not [string]::IsNullOrEmpty([string]$templater.shell_path) -or
        -not [string]::IsNullOrEmpty([string]$templater.user_scripts_folder) -or
        [string]$templater.trigger_on_file_creation_mode -cne 'none' -or
        @($templater.startup_templates).Count -ne 0 -or @($templater.folder_templates).Count -ne 0 -or
        @($templater.file_templates).Count -ne 0)) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-TEMPLATER' -Path "$snapshotRootRelative/plugins/templater-obsidian/data.json" -Message 'Templater snapshot enables an unapproved execution path.'
    }

    $homepage = $values['.obsidian/plugins/homepage/data.json']
    $mainHomepage = $homepage.homepages.'Main Homepage'
    if (($null -eq $mainHomepage) -or [string]$mainHomepage.kind -cne 'Workspace' -or
        [string]$mainHomepage.value -cne 'DeepSeek Harness' -or -not [bool]$mainHomepage.openOnStartup -or
        @($mainHomepage.commands).Count -ne 0) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-HOMEPAGE' -Path "$snapshotRootRelative/plugins/homepage/data.json" -Message 'Homepage must load the approved Workspace without commands.'
    }

    $workspace = $values['.obsidian/workspaces.json']
    $workspaceNames = @($workspace.workspaces.PSObject.Properties.Name)
    $workspaceRaw = if ($sourcePaths.ContainsKey('.obsidian/workspaces.json')) {
        Get-Content -LiteralPath $sourcePaths['.obsidian/workspaces.json'] -Raw -Encoding UTF8
    } else { '' }
    if ([string]$workspace.active -cne 'DeepSeek Harness' -or $workspaceNames.Count -ne 1 -or
        $workspaceNames[0] -cne 'DeepSeek Harness' -or
        $workspaceRaw -notmatch [regex]::Escape('00-控制台/DeepSeek Harness 控制台.md') -or
        $workspaceRaw -match '(?i)claudian-view|欢迎\.md' -or
        $workspaceRaw -match '"(?:query|searchQuery)"\s*:\s*"[^"\s]+') {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-WORKSPACE' -Path "$snapshotRootRelative/workspaces.json" -Message 'Workspace snapshot contains stale, unsafe or unexpected state.'
    }

    $appearance = $values['.obsidian/appearance.json']
    $themeIds = @($ThemeLock.themes | ForEach-Object { [string]$_.id })
    if ($themeIds -cnotcontains [string]$appearance.cssTheme -or
        @($appearance.enabledCssSnippets).Count -ne 1 -or
        [string]$appearance.enabledCssSnippets[0] -cne 'dsh-engineering') {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-APPEARANCE' -Path "$snapshotRootRelative/appearance.json" -Message 'Appearance snapshot references an unlocked theme or snippet.'
    }
    if ($sourcePaths.ContainsKey('.obsidian/snippets/dsh-engineering.css')) {
        $css = Get-Content -LiteralPath $sourcePaths['.obsidian/snippets/dsh-engineering.css'] -Raw -Encoding UTF8
        if ($css -match '(?i)@import|url\s*\(\s*["'']?\s*(?:https?:|data:)') {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-CSS-REMOTE' -Path "$snapshotRootRelative/snippets/dsh-engineering.css" -Message 'CSS snapshot references remote or embedded content.'
        }
    }

    $app = $values['.obsidian/app.json']
    if ([string]$app.attachmentFolderPath -cne '99-系统与附件/附件' -or -not [bool]$app.alwaysUpdateLinks) {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-APP' -Path "$snapshotRootRelative/app.json" -Message 'App snapshot does not preserve the approved attachment/link policy.'
    }
    $templates = $values['.obsidian/templates.json']
    $daily = $values['.obsidian/daily-notes.json']
    if ([string]$templates.folder -cne '90-模板' -or
        [string]$daily.folder -cne '07-开发记录/日报' -or
        [string]$daily.template -cne '90-模板/日报模板') {
        Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-TEMPLATES' -Path $snapshotRootRelative -Message 'Core Templates or Daily Notes snapshot points outside the approved folders.'
    }
    $types = $values['.obsidian/types.json']
    foreach ($requiredType in @('id', 'type', 'status', 'area', 'source_kind', 'source_url', 'observed_at', 'source_sha', 'source_version', 'runtime_package', 'runtime_version', 'platform', 'profile', 'risk', 'review_status', 'created', 'updated')) {
        if (@($types.types.PSObject.Properties.Name) -cnotcontains $requiredType) {
            Add-Issue -Level error -Rule 'CONFIG-SNAPSHOT-TYPES' -Path "$snapshotRootRelative/types.json" -Message "Property type is missing from the snapshot: $requiredType."
        }
    }
}

function Test-GitSafety {
    param([Parameter(Mandatory = $true)][string]$Root)

    $ignorePath = Join-Path $Root '.gitignore'
    if (-not (Test-Path -LiteralPath $ignorePath -PathType Leaf)) {
        Add-Issue -Level error -Rule 'GITIGNORE-MISSING' -Path '.gitignore' -Message '.gitignore must exist before Git initialization.'
        return
    }
    $ignoreLines = @(Get-Content -LiteralPath $ignorePath -Encoding UTF8 | ForEach-Object { $_.Trim() })
    $requiredRules = @(
        '.claudian/',
        '.obsidian/plugins/',
        '.obsidian/themes/',
        '.obsidian/workspace*.json',
        '.trash/',
        '.env*',
        '*.log',
        '*.tmp-*',
        '*.bak-*',
        '*.bootstrap-backup-*',
        '**/.credentials.yaml',
        '**/sessions/',
        '99-系统与附件/automation/*.lock'
    )
    foreach ($rule in $requiredRules) {
        if ($ignoreLines -cnotcontains $rule) {
            Add-Issue -Level error -Rule 'GITIGNORE-RULE' -Path '.gitignore' -Message "Required ignore rule is missing: $rule."
        }
    }

    $gitMarker = Join-Path $Root '.git'
    if (-not (Test-Path -LiteralPath $gitMarker)) {
        Add-Issue -Level warning -Rule 'GIT-NOT-INITIALIZED' -Message 'Git is not initialized; tracked, staged and history checks were not run.'
        return
    }
    $insideWorkTree = @(& git -C $Root rev-parse --is-inside-work-tree 2>$null)
    if ($LASTEXITCODE -ne 0 -or ($insideWorkTree -join '').Trim() -cne 'true') {
        Add-Issue -Level error -Rule 'GIT-REPOSITORY-INVALID' -Path '.git' -Message 'Git marker exists but the Vault is not a valid work tree.'
        return
    }

    $forbiddenPatterns = @(
        '^\.claudian/',
        '^\.obsidian/plugins/',
        '^\.obsidian/themes/',
        '^\.obsidian/workspace.*\.json$',
        '^\.trash/',
        '^99-系统与附件/automation/.*\.lock$',
        '^99-系统与附件/download-cache/',
        '^99-系统与附件/restore-test/',
        '(^|/)\.env[^/]*$',
        '(^|/)[^/]*\.log$',
        '(^|/)\.credentials\.yaml$',
        '(^|/)sessions/',
        '(^|/)\.DS_Store$',
        '(^|/)Thumbs\.db$',
        '(^|/)desktop\.ini$'
    )
    $tracked = @(& git -C $Root ls-files)
    if ($LASTEXITCODE -ne 0) {
        Add-Issue -Level error -Rule 'GIT-COMMAND-FAILED' -Message 'git ls-files failed.'
        return
    }
    foreach ($path in $tracked) {
        $normalized = Convert-ToSlashPath ([string]$path)
        foreach ($pattern in $forbiddenPatterns) {
            if ($normalized -match $pattern) {
                Add-Issue -Level error -Rule 'GIT-FORBIDDEN-TRACKED' -Path $normalized -Message 'Forbidden path is tracked by Git.'
                break
            }
        }
    }
    $staged = @(& git -C $Root diff --cached --name-only --diff-filter=ACMR)
    if ($LASTEXITCODE -ne 0) {
        Add-Issue -Level error -Rule 'GIT-COMMAND-FAILED' -Message 'git diff --cached failed.'
        return
    }
    foreach ($path in $staged) {
        $normalized = Convert-ToSlashPath ([string]$path)
        foreach ($pattern in $forbiddenPatterns) {
            if ($normalized -match $pattern) {
                Add-Issue -Level error -Rule 'GIT-FORBIDDEN-STAGED' -Path $normalized -Message 'Forbidden path is staged by Git.'
                break
            }
        }
    }
    $historyOutput = @(& git -C $Root log --all --format= --name-only 2>$null)
    if ($LASTEXITCODE -ne 0) {
        Add-Issue -Level error -Rule 'GIT-COMMAND-FAILED' -Message 'git log failed.'
        return
    }
    $historyPaths = @($historyOutput | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    foreach ($path in $historyPaths) {
        $normalized = Convert-ToSlashPath ([string]$path)
        foreach ($pattern in $forbiddenPatterns) {
            if ($normalized -match $pattern) {
                Add-Issue -Level error -Rule 'GIT-FORBIDDEN-HISTORY' -Path $normalized -Message 'Forbidden path exists in Git history.'
                break
            }
        }
    }

    $probePaths = @(
        '.claudian/probe.txt',
        '.obsidian/plugins/probe/main.js',
        '.obsidian/themes/probe/theme.css',
        '.obsidian/workspace.json',
        '.obsidian/workspaces.json',
        '.trash/probe.md',
        '.env',
        'probe/.credentials.yaml',
        'probe/sessions/session.json',
        'probe/report.json.tmp-1234',
        'probe/report.json.bak-1234',
        'probe/data.json.bootstrap-backup-1234',
        '99-系统与附件/automation/probe.lock',
        '99-系统与附件/download-cache/probe.bin',
        '99-系统与附件/restore-test/probe.md'
    )
    foreach ($probe in $probePaths) {
        & git -C $Root check-ignore --quiet --no-index -- $probe
        $ignoreExit = $LASTEXITCODE
        if ($ignoreExit -gt 1) {
            Add-Issue -Level error -Rule 'GIT-COMMAND-FAILED' -Path $probe -Message 'git check-ignore failed.'
        }
        elseif ($ignoreExit -ne 0) {
            Add-Issue -Level error -Rule 'GITIGNORE-SEMANTICS' -Path $probe -Message 'Git does not ignore a required forbidden path.'
        }
    }

    $commits = @(& git -C $Root rev-list --all 2>$null)
    if ($LASTEXITCODE -ne 0) {
        Add-Issue -Level error -Rule 'GIT-COMMAND-FAILED' -Message 'git rev-list failed.'
        return
    }
    foreach ($commit in $commits) {
        $grepArguments = @(
            '-C', $Root, 'grep', '-I', '-n', '-i', '-E',
            '-e', 'BEGIN (RSA |OPENSSH |EC |DSA )?PRIVATE KEY',
            '-e', 'sk-[A-Za-z0-9_-]{16,}',
            '-e', 'gh[pousr]_[A-Za-z0-9]{20,}',
            '-e', 'github_pat_[A-Za-z0-9_]{20,}',
            '-e', 'AKIA[0-9A-Z]{16}',
            '-e', 'npm_[A-Za-z0-9]{20,}',
            '-e', 'xox[baprs]-[A-Za-z0-9-]{16,}',
            '-e', 'AIza[0-9A-Za-z_-]{30,}',
            $commit, '--', '.'
        )
        $matches = @(& git @grepArguments 2>$null)
        $grepExit = $LASTEXITCODE
        if ($grepExit -gt 1) {
            Add-Issue -Level error -Rule 'GIT-COMMAND-FAILED' -Message 'git grep failed while scanning history.'
            continue
        }
        foreach ($match in $matches) {
            if ([string]$match -match '^[^:]+:([^:]+):([0-9]+):') {
                $matchedPath = Convert-ToSlashPath $Matches[1]
                Add-Issue -Level error -Rule 'GIT-HISTORY-SECRET' -Path $matchedPath -Line ([int]$Matches[2]) -Message 'Potential secret exists in Git history; matched value is intentionally suppressed.'
            }
            else {
                Add-Issue -Level error -Rule 'GIT-HISTORY-SECRET' -Message 'Potential secret exists in Git history; matched value is intentionally suppressed.'
            }
        }
    }

    $remotes = @(& git -C $Root remote -v 2>$null)
    if ($LASTEXITCODE -ne 0) {
        Add-Issue -Level error -Rule 'GIT-COMMAND-FAILED' -Message 'git remote failed.'
        return
    }
    foreach ($remote in $remotes) {
        if ([string]$remote -match '(?i)https?://[^/\s:@]+:[^@\s/]+@' -or
            [string]$remote -match '(?i)(?:gh[pousr]_|github_pat_)[A-Za-z0-9_]{20,}') {
            Add-Issue -Level error -Rule 'GIT-REMOTE-SECRET' -Message 'A Git remote URL appears to embed credentials; the URL is intentionally suppressed.'
        }
    }
}

function Test-BaselineManifest {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$ManifestPath
    )

    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        Add-Issue -Level error -Rule 'BASELINE-MANIFEST-MISSING' -Path $ManifestPath -Message 'Requested baseline manifest does not exist.'
        return
    }
    $manifest = Read-JsonFile -Path $ManifestPath -DisplayPath $ManifestPath
    if ($null -eq $manifest) {
        return
    }
    $entries = if ($null -ne $manifest.files) { @($manifest.files) } else { @($manifest) }
    foreach ($entry in $entries) {
        $relative = Convert-ToSlashPath ([string]$entry.path)
        if ([string]::IsNullOrWhiteSpace($relative) -or
            [System.IO.Path]::IsPathRooted($relative) -or
            $relative -match '(^|/)\.\.(/|$)') {
            Add-Issue -Level error -Rule 'BASELINE-PATH-UNSAFE' -Path $relative -Message 'Baseline entry is not a safe Vault-relative path.'
            continue
        }
        if (Test-ExcludedPath -RelativePath $relative) {
            continue
        }
        $target = Get-NormalizedPath (Join-Path $Root $relative.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
        if ((-not (Test-PathInsideRoot -Root $Root -Path $target)) -or
            (Test-ReparsePointInPath -Root $Root -Path $target)) {
            Add-Issue -Level error -Rule 'BASELINE-PATH-UNSAFE' -Path $relative -Message 'Baseline entry resolves outside the Vault or through a reparse point.'
            continue
        }
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Add-Issue -Level error -Rule 'BASELINE-FILE-MISSING' -Path $relative -Message 'File recorded in the baseline is missing.'
            continue
        }
        $item = Get-Item -LiteralPath $target -Force
        if (($null -ne $entry.length) -and [int64]$item.Length -ne [int64]$entry.length) {
            Add-Issue -Level error -Rule 'BASELINE-LENGTH-CHANGED' -Path $relative -Message 'File length differs from the baseline.'
        }
        if (($null -ne $entry.sha256) -and (Get-FileSha256 $target) -ne ([string]$entry.sha256).ToLowerInvariant()) {
            Add-Issue -Level error -Rule 'BASELINE-HASH-CHANGED' -Path $relative -Message 'File SHA-256 differs from the baseline.'
        }
    }
}

function Write-AtomicJson {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value
    )

    $parent = Split-Path -Parent $Path
    [System.IO.Directory]::CreateDirectory($parent) | Out-Null
    $temp = $Path + '.tmp-' + [guid]::NewGuid().ToString('N')
    $backup = $Path + '.bak-' + [guid]::NewGuid().ToString('N')
    try {
        [System.IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 12), $script:Utf8NoBom)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [System.IO.File]::Replace($temp, $Path, $backup, $true)
        }
        else {
            [System.IO.File]::Move($temp, $Path)
        }
    }
    finally {
        foreach ($cleanup in @($temp, $backup)) {
            if (Test-Path -LiteralPath $cleanup -PathType Leaf) {
                [System.IO.File]::Delete($cleanup)
            }
        }
    }
}

if ([string]::IsNullOrWhiteSpace($VaultPath)) {
    $VaultPath = Join-Path $PSScriptRoot '..\..'
}
$VaultPath = Get-NormalizedPath $VaultPath
if (-not (Test-Path -LiteralPath $VaultPath -PathType Container)) {
    throw "Vault does not exist: $VaultPath"
}

$requiredDirectories = @(
    '00-控制台', '01-产品与需求', '02-官方基线', '03-架构地图',
    '04-定制设计', '05-插件生态', '06-实验评测', '07-开发记录',
    '08-安全运维', '09-版本发布', '90-模板', '99-系统与附件'
)
foreach ($relative in $requiredDirectories) {
    if (-not (Test-Path -LiteralPath (Join-Path $VaultPath $relative) -PathType Container)) {
        Add-Issue -Level error -Rule 'VAULT-DIRECTORY-MISSING' -Path $relative -Message 'Required Vault directory is missing.'
    }
}
$requiredFiles = @(
    '.gitignore',
    'obsidian-theme.lock.json',
    'obsidian-plugins.lock.json',
    'script-dependencies.lock.json',
    '99-系统与附件/脱敏配置/obsidian-config.lock.json',
    '99-系统与附件/scripts/verify-vault.ps1',
    '99-系统与附件/scripts/verify-yaml.cjs',
    '99-系统与附件/scripts/bootstrap-obsidian.ps1',
    '99-系统与附件/scripts/backup-vault.ps1'
)
foreach ($relative in $requiredFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $VaultPath $relative.Replace('/', [System.IO.Path]::DirectorySeparatorChar)) -PathType Leaf)) {
        Add-Issue -Level error -Rule 'VAULT-FILE-MISSING' -Path $relative -Message 'Required recovery or verification file is missing.'
    }
}

Assert-ExclusionContract
$safeFiles = @(Get-SafeVaultFiles -Root $VaultPath)
foreach ($file in $safeFiles | Where-Object { $_.Extension -ieq '.json' }) {
    $relative = Convert-ToSlashPath (Get-RelativePathCompat -BasePath $VaultPath -TargetPath $file.FullName)
    if ($file.Length -gt $script:MaxTextFileBytes) {
        Add-Issue -Level error -Rule 'JSON-FILE-SIZE' -Path $relative -Message 'JSON file exceeds the verification size limit.'
        continue
    }
    [void](Read-JsonFile -Path $file.FullName -DisplayPath $relative)
}

$themeLock = Read-JsonFile -Path (Join-Path $VaultPath 'obsidian-theme.lock.json') -DisplayPath 'obsidian-theme.lock.json'
$pluginLock = Read-JsonFile -Path (Join-Path $VaultPath 'obsidian-plugins.lock.json') -DisplayPath 'obsidian-plugins.lock.json'
Test-ObsidianLocks -Root $VaultPath -ThemeLock $themeLock -PluginLock $pluginLock

$yamlFiles = @($safeFiles | Where-Object { $_.Extension -in @('.md', '.base', '.yaml', '.yml') })
$yamlResults = Invoke-YamlValidation -Files $yamlFiles -Root $VaultPath -ScriptRoot $PSScriptRoot
Test-FrontmatterContracts -YamlResults $yamlResults
Test-SensitiveContent -Files $safeFiles -Root $VaultPath
Test-VaultConfiguration -Root $VaultPath -PluginLock $pluginLock
Test-ObsidianConfigSnapshot -Root $VaultPath -ThemeLock $themeLock -PluginLock $pluginLock
Test-GitSafety -Root $VaultPath

if (-not [string]::IsNullOrWhiteSpace($BaselineManifestPath)) {
    Test-BaselineManifest -Root $VaultPath -ManifestPath (Get-NormalizedPath $BaselineManifestPath)
}

$summary = [pscustomobject]@{
    checkedAt = (Get-Date).ToString('o')
    vaultName = Split-Path -Leaf $VaultPath
    safeFileCount = $safeFiles.Count
    yamlDocumentCount = @($yamlResults | Where-Object { [bool]$_.hasDocument }).Count
    errorCount = @($script:Issues | Where-Object { $_.level -eq 'error' }).Count
    warningCount = @($script:Issues | Where-Object { $_.level -eq 'warning' }).Count
    issues = @($script:Issues)
}

if (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
    $automationRoot = Get-NormalizedPath (Join-Path $VaultPath '99-系统与附件\automation')
    $resolvedReportPath = Get-NormalizedPath $ReportPath
    $reportParent = Get-NormalizedPath (Split-Path -Parent $resolvedReportPath)
    if ([System.IO.Path]::GetExtension($resolvedReportPath) -cne '.json' -or
        (-not (Test-PathInsideRoot -Root $automationRoot -Path $resolvedReportPath)) -or
        (Test-ReparsePointInPath -Root $VaultPath -Path $reportParent)) {
        throw 'ReportPath must be a JSON file inside the Vault automation directory without reparse points.'
    }
    [System.IO.Directory]::CreateDirectory($reportParent) | Out-Null
    if (Test-ReparsePointInPath -Root $VaultPath -Path $reportParent) {
        throw 'ReportPath parent became a reparse point.'
    }
    $lockPath = $resolvedReportPath + '.lock'
    $lockStream = $null
    try {
        $lockStream = New-Object System.IO.FileStream(
            $lockPath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
        Write-AtomicJson -Path $resolvedReportPath -Value $summary
    }
    finally {
        if ($null -ne $lockStream) {
            $lockStream.Dispose()
        }
    }
}

$script:Issues |
    Sort-Object @{ Expression = { if ($_.level -eq 'error') { 0 } else { 1 } } }, rule, path, line |
    Format-Table level, rule, path, line, message -AutoSize -Wrap
$summaryText = "Verified {0} safe files and {1} YAML documents: {2} error(s), {3} warning(s)." -f @(
    $summary.safeFileCount,
    $summary.yamlDocumentCount,
    $summary.errorCount,
    $summary.warningCount
)
Write-Host $summaryText

if ($script:DependencyFailure) {
    exit 30
}
if ($summary.errorCount -gt 0 -or ($WarningsAsErrors -and $summary.warningCount -gt 0)) {
    exit 20
}
if ($summary.warningCount -gt 0) {
    exit 10
}
exit 0
