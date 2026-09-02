[CmdletBinding()]
param(
  [string]$ApiKey,
  [string]$ModelId,
  [string]$ConfigRoot,
  [string]$BackupRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$profileId = 'orcarouter'
$gatewayBaseUrl = 'https://api.orcarouter.ai'
$backupRoot = if ([string]::IsNullOrWhiteSpace($BackupRoot)) {
  Join-Path $env:LOCALAPPDATA 'Claude-zh-CN-official-backup\orcarouter'
} else {
  [System.IO.Path]::GetFullPath($BackupRoot.Trim())
}

function Write-JsonFile {
  param(
    [Parameter(Mandatory = $true)]$Object,
    [Parameter(Mandatory = $true)][string]$Path
  )

  $parent = Split-Path -Parent $Path
  if (-not (Test-Path $parent)) {
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
  }

  $json = $Object | ConvertTo-Json -Depth 20
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($Path, $json + [Environment]::NewLine, $utf8NoBom)
}

function Read-JsonFile {
  param([Parameter(Mandatory = $true)][string]$Path)
  return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Set-JsonProperty {
  param(
    [Parameter(Mandatory = $true)]$Object,
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)]$Value
  )

  $property = $Object.PSObject.Properties[$Name]
  if ($null -eq $property) {
    Add-Member -InputObject $Object -MemberType NoteProperty -Name $Name -Value $Value
  } else {
    $property.Value = $Value
  }
}

function Resolve-Claude3pRoot {
  param([string]$ExplicitRoot)

  if (-not [string]::IsNullOrWhiteSpace($ExplicitRoot)) {
    return [System.IO.Path]::GetFullPath($ExplicitRoot.Trim())
  }

  $candidates = @(
    (Join-Path $env:LOCALAPPDATA 'Claude-3p'),
    (Join-Path $env:APPDATA 'Claude-3p')
  )

  $packages = Join-Path $env:LOCALAPPDATA 'Packages'
  if (Test-Path $packages) {
    $storeRoots = Get-ChildItem -LiteralPath $packages -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue |
      ForEach-Object { Join-Path $_.FullName 'LocalCache\Roaming\Claude-3p' }
    $candidates += $storeRoots
  }

  foreach ($candidate in $candidates) {
    if ((Test-Path (Join-Path $candidate 'configLibrary')) -or
        (Test-Path (Join-Path $candidate 'claude_desktop_config.json'))) {
      return $candidate
    }
  }

  return $candidates[0]
}

function ConvertTo-PlainText {
  param([Parameter(Mandatory = $true)][Security.SecureString]$SecureValue)

  $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureValue)
  try {
    return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
  } finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
  }
}

function Get-ApiKey {
  if (-not [string]::IsNullOrWhiteSpace($ApiKey)) {
    return $ApiKey.Trim()
  }

  $environmentKey = [Environment]::GetEnvironmentVariable('ORCAROUTER_API_KEY')
  if (-not [string]::IsNullOrWhiteSpace($environmentKey)) {
    Write-Host 'Using ORCAROUTER_API_KEY from the environment.' -ForegroundColor DarkGray
    return $environmentKey.Trim()
  }

  Write-Host 'Enter OrcaRouter API Key (input is hidden):' -ForegroundColor Yellow
  $secureKey = Read-Host -AsSecureString
  $plainKey = ConvertTo-PlainText $secureKey
  if ([string]::IsNullOrWhiteSpace($plainKey)) {
    throw 'API Key cannot be empty.'
  }
  return $plainKey.Trim()
}

function Get-ModelIds {
  if (-not [string]::IsNullOrWhiteSpace($ModelId)) {
    $models = @($ModelId -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($models.Count -eq 0) {
      throw 'At least one model ID is required.'
    }
    return $models
  }

  $defaultModel = 'anthropic/claude-sonnet-4.6'
  $inputModel = Read-Host "Model ID(s), comma-separated (press Enter for $defaultModel)"
  if ([string]::IsNullOrWhiteSpace($inputModel)) {
    return @($defaultModel)
  }

  $models = @($inputModel -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($models.Count -eq 0) {
    throw 'At least one model ID is required.'
  }
  return $models
}

function Get-ModelTier {
  param([string]$Id)
  if ($Id -match '(?i)opus') { return 'opus' }
  if ($Id -match '(?i)sonnet') { return 'sonnet' }
  if ($Id -match '(?i)haiku') { return 'haiku' }
  return $null
}

function New-ModelEntries {
  param([string[]]$ModelIds)

  return @($ModelIds | ForEach-Object {
    $entry = [ordered]@{
      name = $_
      labelOverride = $_
    }
    $tier = Get-ModelTier $_
    if ($null -ne $tier) {
      $entry.anthropicFamilyTier = $tier
    }
    [pscustomobject]$entry
  })
}

function Backup-ExistingConfig {
  param(
    [Parameter(Mandatory = $true)][string]$Library,
    [Parameter(Mandatory = $true)][string]$ProfilePath,
    [Parameter(Mandatory = $true)][string]$MetaPath,
    [Parameter(Mandatory = $true)][string]$ModePath
  )

  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $destination = Join-Path $backupRoot $stamp
  New-Item -ItemType Directory -Force -Path $destination | Out-Null

  foreach ($source in @($ProfilePath, $MetaPath, $ModePath)) {
    if (Test-Path $source) {
      Copy-Item -LiteralPath $source -Destination (Join-Path $destination (Split-Path -Leaf $source)) -Force
    }
  }

  Write-Host "Previous configuration backed up to: $destination" -ForegroundColor DarkGray
}

$key = Get-ApiKey
if ($key -notmatch '^sk-orca-') {
  Write-Warning 'This key does not use the usual sk-orca- prefix; continuing, but verify it came from OrcaRouter.'
}

$root = Resolve-Claude3pRoot $ConfigRoot
$library = Join-Path $root 'configLibrary'
$profilePath = Join-Path $library ($profileId + '.json')
$metaPath = Join-Path $library '_meta.json'
$modePath = Join-Path $root 'claude_desktop_config.json'
$models = Get-ModelIds

if (-not (Test-Path $library)) {
  New-Item -ItemType Directory -Force -Path $library | Out-Null
}

Backup-ExistingConfig -Library $library -ProfilePath $profilePath -MetaPath $metaPath -ModePath $modePath

$profile = [ordered]@{
  inferenceProvider = 'gateway'
  inferenceCredentialKind = 'static'
  inferenceGatewayBaseUrl = $gatewayBaseUrl
  inferenceGatewayApiKey = $key
  inferenceGatewayAuthScheme = 'bearer'
  inferenceModels = New-ModelEntries $models
}
Write-JsonFile -Object ([pscustomobject]$profile) -Path $profilePath

$meta = if (Test-Path $metaPath) { Read-JsonFile $metaPath } else { [pscustomobject]@{ appliedId = $null; entries = @() } }
$existingEntries = if ($meta.PSObject.Properties['entries']) { @($meta.entries) } else { @() }
$keptEntries = @($existingEntries | Where-Object { $_.id -ne $profileId })
Set-JsonProperty -Object $meta -Name 'entries' -Value @($keptEntries + [pscustomobject]@{ id = $profileId; name = 'OrcaRouter' })
Set-JsonProperty -Object $meta -Name 'appliedId' -Value $profileId
Write-JsonFile -Object $meta -Path $metaPath

$mode = if (Test-Path $modePath) { Read-JsonFile $modePath } else { [pscustomobject]@{} }
Set-JsonProperty -Object $mode -Name 'deploymentMode' -Value '3p'
Write-JsonFile -Object $mode -Path $modePath

Write-Host ''
Write-Host 'OrcaRouter configuration complete.' -ForegroundColor Green
Write-Host "Configuration root: $root"
Write-Host "Models:             $($models -join ', ')"
Write-Host 'Endpoint:           https://api.orcarouter.ai/v1/messages (used by Claude Desktop)'
Write-Host 'Fully quit and reopen Claude Desktop for the configuration to take effect.' -ForegroundColor Yellow
Write-Host 'To switch back to first-party Claude, disable OrcaRouter in third-party inference settings or set deploymentMode back to 1p.' -ForegroundColor Yellow
