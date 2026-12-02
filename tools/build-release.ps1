# Release build for publishing: same as `cargo build --release`, but the build PC's folders
# (user profile with the cargo registry, and this project's path) are replaced in the .exe
# with neutral names, so a published binary doesn't show whose PC built it or where.
# (Cargo's own trim-paths option is still nightly-only.)
#
# RUSTFLAGS from the environment replace .cargo/config.toml's rustflags, so the static C
# runtime flag from there is repeated here. CARGO_ENCODED_RUSTFLAGS keeps paths with
# spaces intact (arguments are separated by 0x1F).
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$sep = [char]0x1F
$flags = @(
    '-C', 'target-feature=+crt-static',
    "--remap-path-prefix=$env:USERPROFILE=~",
    "--remap-path-prefix=$root=."
)
$env:CARGO_ENCODED_RUSTFLAGS = $flags -join $sep
try {
    Push-Location $root
    cargo build --release @args
    if ($LASTEXITCODE) { throw "cargo build failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
    Remove-Item Env:CARGO_ENCODED_RUSTFLAGS
}

$dir = if ($env:CARGO_TARGET_DIR) { Join-Path $root $env:CARGO_TARGET_DIR } else { Join-Path $root 'target' }
$exe = Join-Path $dir 'release\KVM-Control-Plus.exe'
$text = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($exe))
foreach ($p in @($env:USERPROFILE, $root, $env:COMPUTERNAME)) {
    if ($text.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0) { throw "$exe still contains '$p'" }
}
Write-Host "OK: $exe has no build-PC paths or name."
