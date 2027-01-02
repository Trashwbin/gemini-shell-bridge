param(
    [string]$OutPath = ""
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourcesDir = Join-Path $scriptDir "Sources"
$prebuiltDir = Join-Path $scriptDir "prebuilt"
if (-not $OutPath) {
    $OutPath = Join-Path $prebuiltDir "GeminiShellBridge.exe"
}

$csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) {
    throw "Built-in .NET Framework 4.8 compiler not found at $csc"
}

$refBase = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319"
$wpfBase = Join-Path $refBase "WPF"

New-Item -ItemType Directory -Path (Split-Path -Parent $OutPath) -Force | Out-Null

$csFiles = Get-ChildItem -Path $sourcesDir -Filter "*.cs" | Sort-Object Name | ForEach-Object { $_.FullName }
if (-not $csFiles -or $csFiles.Count -eq 0) {
    throw "No C# source files found under $sourcesDir"
}

$refs = @(
    "/r:System.dll",
    "/r:System.Core.dll",
    "/r:System.Drawing.dll",
    "/r:System.Windows.Forms.dll",
    "/r:System.Web.Extensions.dll",
    "/r:$wpfBase\WindowsBase.dll",
    "/r:$wpfBase\UIAutomationClient.dll",
    "/r:$wpfBase\UIAutomationTypes.dll"
)

$compileArgs = @(
    "/nologo",
    "/optimize+",
    "/target:winexe",
    "/platform:x64",
    "/utf8output",
    "/out:$OutPath"
) + $refs + $csFiles

Write-Host "[build.ps1] Compiling $($csFiles.Count) C# files with built-in .NET 4.8 csc.exe..."
& $csc @compileArgs
if ($LASTEXITCODE -ne 0) {
    throw "csc.exe failed with exit code $LASTEXITCODE"
}

$size = (Get-Item $OutPath).Length
Write-Host "[build.ps1] Built $OutPath ($size bytes)"
