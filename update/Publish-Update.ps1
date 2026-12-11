[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$SourceDirectory,
    [string]$Destination,
    [string]$LauncherExe,
    [string]$Notes = '',
    [string[]]$Exclude = @(
        'game/config/distant_mist/speech/*',
        'game/config/prizma/maps/*',
        'game/config/showthelyrics/*'
    )
)

# GitHub güncelleme klasörünü hazırlar:
#   update/manifest.json          -> sürüm, dosya listesi, SHA-256, silinecekler
#   update/files/game/mods/...    -> mod jar'ları
#   update/files/game/config/...  -> yapılandırma dosyaları
#   update/files/launcher/...     -> (isteğe bağlı) yeni launcher exe'si
#
# Kullanım:
#   .\Publish-Update.ps1 -Version 5.0.3 -LauncherExe ..\launcher-wpf\bin\Release\net48\ZithiumLauncher.exe
#   .\Publish-Update.ps1 -Version 5.0.4 -Notes "yeni mod"
#
# Sonra update klasörünü GitHub deposuna (main/update) yükle.

$ErrorActionPreference = 'Stop'
$v5Root = Split-Path -Parent $PSScriptRoot
$workspace = Split-Path -Parent $v5Root

try { $packageVersion = [version]$Version } catch { throw "Geçersiz sürüm: $Version" }
if (-not $Destination) { $Destination = $PSScriptRoot }
if (-not $SourceDirectory) {
    $SourceDirectory = Join-Path $workspace 'Zithium-Portable v4.0\.zithium-veri'
}

$source = (Resolve-Path -LiteralPath $SourceDirectory).ProviderPath
$destination = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($Destination)).FullName
$manifestPath = Join-Path $destination 'manifest.json'

$previous = $null
if ([IO.File]::Exists($manifestPath)) {
    try { $previous = [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json }
    catch { Write-Warning "Eski manifest okunamadı, sıfırdan oluşturulacak." }
}

$oldPaths = @{}
if ($previous -and $previous.files) {
    foreach ($entry in $previous.files) {
        if ($entry.path) { $oldPaths[[string]$entry.path] = $true }
    }
}

# Modlar + yapılandırma
$items = @()
$modsDirectory = Join-Path $source 'game\mods'
if (Test-Path -LiteralPath $modsDirectory) {
    $items += @(Get-ChildItem -LiteralPath $modsDirectory -File -Filter '*.jar' | ForEach-Object {
        [pscustomobject]@{ Relative = 'game/mods/' + $_.Name; File = $_ }
    })
} else {
    throw "Mod klasörü bulunamadı: $modsDirectory"
}

$configDirectory = Join-Path $source 'game\config'
if (Test-Path -LiteralPath $configDirectory) {
    $configRoot = (Resolve-Path -LiteralPath $configDirectory).ProviderPath.TrimEnd('\')
    $patterns = @($Exclude | Where-Object { $_ } | ForEach-Object {
        [Management.Automation.WildcardPattern]::new($_, [Management.Automation.WildcardOptions]::IgnoreCase)
    })
    $skipped = 0
    $configFiles = @(Get-ChildItem -LiteralPath $configRoot -File -Recurse | ForEach-Object {
        $relative = 'game/config/' + $_.FullName.Substring($configRoot.Length + 1).Replace('\', '/')
        foreach ($pattern in $patterns) {
            if ($pattern.IsMatch($relative)) { $skipped++; return }
        }
        [pscustomobject]@{ Relative = $relative; File = $_ }
    })
    if ($skipped -gt 0) { Write-Output "Hariç tutulan config dosyası: $skipped" }
    $items += @($configFiles)
}

$items = @($items | Sort-Object Relative)

$files = @()
foreach ($item in $items) {
    $relative = $item.Relative
    $target = Join-Path (Join-Path $destination 'files') $relative.Replace('/', '\')
    $parent = Split-Path -Parent $target
    if ($parent) { $null = [IO.Directory]::CreateDirectory($parent) }
    Copy-Item -LiteralPath $item.File.FullName -Destination $target -Force

    $hash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
    $encoded = (($relative -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    $files += [ordered]@{
        path   = $relative
        url    = 'files/' + $encoded + '?v=' + $packageVersion.ToString()
        sha256 = $hash
        size   = (Get-Item -LiteralPath $target).Length
    }
    $null = $oldPaths.Remove($relative)
}

# Launcher güncellemesi
$launcherEntry = $null
if ($LauncherExe) {
    $launcherPath = (Resolve-Path -LiteralPath $LauncherExe).ProviderPath
    $launcherVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($launcherPath).FileVersion
    if (-not $launcherVersion) { throw "Launcher sürümü okunamadı: $launcherPath" }
    $currentVersion = [version]'0.0.0.0'
    if ($previous -and $previous.launcher -and $previous.launcher.version) {
        try { $currentVersion = [version]$previous.launcher.version } catch { }
    }
    if ([version]$launcherVersion -le $currentVersion) {
        $launcherEntry = $previous.launcher
        Write-Output "Launcher zaten $currentVersion; yeni launcher eklenmedi."
    } else {
        $launcherTarget = Join-Path $destination 'files\launcher\ZithiumLauncher.exe'
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $launcherTarget))
        Copy-Item -LiteralPath $launcherPath -Destination $launcherTarget -Force
        $launcherEntry = [ordered]@{
            version = $launcherVersion
            url     = 'files/launcher/ZithiumLauncher.exe'
            sha256  = (Get-FileHash -LiteralPath $launcherTarget -Algorithm SHA256).Hash.ToLowerInvariant()
            size    = (Get-Item -LiteralPath $launcherTarget).Length
        }
        Write-Output "Launcher güncellemesi eklendi: v$launcherVersion"
    }
} elseif ($previous -and $previous.launcher) {
    $launcherEntry = $previous.launcher
}
if ($null -eq $launcherEntry) {
    $launcherEntry = [ordered]@{ version = ''; url = ''; sha256 = ''; size = 0 }
}

$delete = @($oldPaths.Keys | Sort-Object)
if ($delete.Count -gt 0) {
    foreach ($relative in $delete) {
        $stale = Join-Path (Join-Path $destination 'files') $relative.Replace('/', '\')
        if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Force }
        Write-Output "Silinecek: $relative"
    }
}

$manifest = [ordered]@{
    version  = $packageVersion.ToString()
    notes    = $Notes
    files    = $files
    delete   = $delete
    launcher = $launcherEntry
}

if ($files.Count -eq 0) { throw 'Güncelleme listesi boş; mod veya config bulunamadı.' }
$json = $manifest | ConvertTo-Json -Depth 6
[IO.File]::WriteAllText($manifestPath, $json, [Text.UTF8Encoding]::new($false))

Write-Output ''
Write-Output ("Manifest hazır: {0}" -f $manifestPath)
Write-Output ("Sürüm: {0} | dosya: {1} | silinecek: {2}" -f $manifest.version, $files.Count, $delete.Count)
Write-Output 'Bu klasörü GitHub deposunda update/ altına yükleyip launcher ayarlarındaki depoları güncelle.'
