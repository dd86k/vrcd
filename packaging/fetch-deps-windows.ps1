#Requires -Version 5.1
<#
.SYNOPSIS
    Fetches the Windows build and runtime dependencies for vrcd desktop and server.

.DESCRIPTION
    Windows ships none of what vrcd loads at run time, so the pieces have to
    travel with the binaries. This downloads them, and builds what cannot be
    downloaded ready-made: an sqlite3 library to link against, and static
    FreeType and HarfBuzz for dentrite. Both need the Visual Studio C++ tools.

    Everything lands under -Dest:
        bin\        DLLs to ship next to the executables
        licenses\   what the shipped and linked libraries require us to carry
        cache\      the downloaded archives, kept so a re-run is free
        build\      the same archives expanded, and safe to delete

    Except sqlite3.lib, which goes to the repository root (see Build-Sqlite),
    and dentrite's libraries, which go to deps\ in its package folder (see
    Get-DentriteLibraries).

    Run this once, then packaging\package-windows.ps1.

.PARAMETER Dest
    Where to put everything. Defaults to packaging\deps beside this script.

.PARAMETER Force
    Re-download and rebuild even when the outputs are already present.
#>
[CmdletBinding()]
param(
    [string] $Dest = (Join-Path $PSScriptRoot 'deps'),
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Invoke-WebRequest spends more time drawing its progress bar than downloading.
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ZipFile, for taking single files out of an archive.
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Pinned so a release is reproducible and a bump is a visible commit. These are
# the only lines in this file that should need touching.
#
# Every archive is checked. curl.se publishes a sha256 and this is it; sqlite.org
# publishes a SHA3-256, which Get-FileHash cannot compute, so what is pinned here
# is the sha256 of the archive whose SHA3-256 matched the site (do not paste the
# hash off sqlite.org into this, it will never match). SDL publishes neither, so
# theirs were recorded when the version was pinned, which still catches an asset
# that changed under a tag that did not.
# SDL3 is the VC devel zip: SDL3.lib for dentrite to link, and SDL3.dll.
$SDL3Version      = '3.4.18'
$SDL3Sha256       = '78d84602ae616cfe26b33a73b7d3b9b6b56e8a6650e53d92c9c6ca938f747acd'
$SDL3ImageVersion = '3.4.6'
$SDL3ImageSha256  = 'b851a5203b3ecf928541eef6b563f7db39ec1b1732f130d9afc11050ac76c7a6'
# Screen reader bridge dentrite loads. Follow the version its c\accesskit.d was checked against.
$AccessKitVersion = '0.23.2'
$AccessKitSha256  = 'c7fa84f8f34fca909f662375737a54f98b17cf9eae51fffd94ab3d9f662e3681'
# curl.se's own builds. 8.11 is the floor: WebSocket support stopped being
# experimental there, and the server's event stream is a WebSocket.
$CurlBuild        = '8.24.0_4'
$CurlSha256       = '0dde57adcdb805c3eb0a1200d944527c19c16bddc84c5465ce3efdad7b4e4064'
$SqliteYear       = '2026'
$SqliteAmalgam    = 'sqlite-amalgamation-3530400'
$SqliteSha256     = '1e71ddf93849c6a6ecf58b827c0692073d2dd7ee40196158068f7b29f422e87d'
# Sources for dentrite's tools\deps.d, which builds FreeType and HarfBuzz
# static. GitHub tag archives. zlib and libpng are compiled into FreeType and
# their versions are set by deps.d, so they follow the pinned dentrite.
$FreetypeVersion  = '2.13.3'
$FreetypeSha256   = 'a7165cb405dfce349ae64d6f59efb2567565ca8edbacbeff2a8d0e4cfa779cf5'
$HarfbuzzVersion  = '15.2.0'
$HarfbuzzSha256   = '5198d225b59c3d5165aa07c53f5ca7ca9e5cda2fc250b23bd77420566bb66f63'
$ZlibVersion      = '1.4'
$ZlibSha256       = '64f72be1b529f25bfb3f004f9a0ef8d1e51ebc36ca13fe383af1d5ee51cb7010'
$LibpngVersion    = '1.6.59'
$LibpngSha256     = '6fd97a1e5e2ac55cec0a538a9800a351eb3844086736291844ebd12db72ba433'

$RootDir    = Split-Path -Parent $PSScriptRoot
$BinDir     = Join-Path $Dest 'bin'
$LicenseDir = Join-Path $Dest 'licenses'
$CacheDir   = Join-Path $Dest 'cache'
# Expanded archives live apart from the archives themselves, so that cache\ is
# only ever the downloads: it is what CI caches, and the extracted copies would
# double its size for something that is thrown away and redone every run.
$WorkDir    = Join-Path $Dest 'build'

function New-Directories
{
    foreach ($dir in @($BinDir, $LicenseDir, $CacheDir, $WorkDir))
    {
        if (-not (Test-Path $dir))
        {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
}

# Downloads to the cache and returns the local path. A cached archive is reused:
# these are pinned by version, so a file that is already here is the right one.
function Get-Archive
{
    param(
        [Parameter(Mandatory)] [string] $Url,
        [Parameter(Mandatory)] [string] $Name,
        [string] $Sha256
    )

    $path = Join-Path $CacheDir $Name

    if ((Test-Path $path) -and (-not $Force))
    {
        Write-Host "  cached: $Name"
    }
    else
    {
        Write-Host "  downloading: $Name"
        Invoke-WebRequest -Uri $Url -OutFile $path -UseBasicParsing
    }

    if ($Sha256)
    {
        $actual = (Get-FileHash -Path $path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $Sha256.ToLowerInvariant())
        {
            throw "checksum mismatch for ${Name}: expected $Sha256, got $actual"
        }
    }

    return $path
}

# Expands into a fresh directory and returns it. Fresh because a half-extracted
# leftover from an interrupted run would otherwise be taken as good.
function Expand-Package
{
    param([Parameter(Mandatory)] [string] $Path)

    $dir = Join-Path $WorkDir ([IO.Path]::GetFileNameWithoutExtension($Path))
    if (Test-Path $dir)
    {
        Remove-Item -Path $dir -Recurse -Force
    }

    Expand-Archive -Path $Path -DestinationPath $dir -Force
    return $dir
}

function Copy-Payload
{
    param(
        [Parameter(Mandatory)] [string] $From,
        [Parameter(Mandatory)] [string] $To
    )

    if (-not (Test-Path $From))
    {
        throw "expected file missing from archive: $From"
    }

    Copy-Item -Path $From -Destination $To -Force
}

# The SDL_image runtime zip is flat: the DLL alongside LICENSE.txt (zlib) and
# a couple of markdown files.
function Get-Sdl
{
    param(
        [Parameter(Mandatory)] [string] $Repo,
        [Parameter(Mandatory)] [string] $Component,
        [Parameter(Mandatory)] [string] $Version,
        [Parameter(Mandatory)] [string] $Sha256
    )

    $name = "$Component-$Version-win32-x64.zip"
    $url  = "https://github.com/libsdl-org/$Repo/releases/download/release-$Version/$name"

    $dir = Expand-Package (Get-Archive -Url $url -Name $name -Sha256 $Sha256)

    Copy-Payload (Join-Path $dir "$Component.dll") (Join-Path $BinDir "$Component.dll")
    Copy-Payload (Join-Path $dir 'LICENSE.txt') (Join-Path $LicenseDir "$Component-LICENSE.txt")
}

function Get-SdlImage
{
    Write-Host '==> SDL3_image...'

    # Optional: dentrite loads it at run time to decode pictures.
    # SDL3_image also carries an optional\ directory (avif, tiff, webp, and --
    # unlike SDL2_image -- libpng). Avatar and world thumbnails are PNG and
    # JPEG, and the core DLL decodes both on its own when those are absent, so
    # they are left behind rather than shipped unused.
    Get-Sdl -Repo 'SDL_image' -Component 'SDL3_image' -Version $SDL3ImageVersion -Sha256 $SDL3ImageSha256
}

# Copies $Entry, a path under the archive's top directory, out of $Zip to $To.
function Copy-ZipEntry
{
    param(
        [Parameter(Mandatory)] [string] $Zip,
        [Parameter(Mandatory)] [string] $Entry,
        [Parameter(Mandatory)] [string] $To
    )

    $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
    try
    {
        $top  = $archive.Entries[0].FullName.Split('/')[0]
        $item = $archive.GetEntry("$top/$Entry")
        if (-not $item)
        {
            throw "expected file missing from archive: $Zip ($top/$Entry)"
        }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($item, $To, $true)
    }
    finally
    {
        $archive.Dispose()
    }
}

# Optional: dentrite loads it at run time for screen readers.
function Get-AccessKit
{
    Write-Host '==> AccessKit...'

    $name = "accesskit-c-$AccessKitVersion.zip"
    $url  = "https://github.com/AccessKit/accesskit-c/releases/download/$AccessKitVersion/$name"
    $zip  = Get-Archive -Url $url -Name $name -Sha256 $AccessKitSha256

    Copy-ZipEntry $zip 'lib/windows/x86_64/msvc/shared/accesskit.dll' (Join-Path $BinDir 'accesskit.dll')
    Copy-ZipEntry $zip 'LICENSE-MIT' (Join-Path $LicenseDir 'AccessKit-LICENSE.txt')
    Copy-ZipEntry $zip 'LICENSE.chromium' (Join-Path $LicenseDir 'AccessKit-LICENSE.chromium.txt')
}

# Package folder of dentrite in dub's cache, at the commit desktop\dub.sdl pins.
# dub is only asked when it is missing, since it contacts every git remote.
function Find-Dentrite
{
    $sdl = Get-Content -Path (Join-Path $RootDir 'desktop\dub.sdl') -Raw
    if ($sdl -notmatch 'dependency\s+"dentrite[^"]*"[^\r\n]*version="([0-9a-f]{40})"')
    {
        throw 'no dentrite commit in desktop\dub.sdl'
    }
    $commit = $Matches[1]

    $dubHome = if ($env:DUB_HOME) { $env:DUB_HOME } else { Join-Path $env:LOCALAPPDATA 'dub' }
    $path    = Join-Path $dubHome "packages\dentrite\$commit\dentrite"
    if (-not (Test-Path $path))
    {
        Write-Host '  dentrite not in the dub cache, fetching'
        Push-Location $RootDir
        try
        {
            & dub upgrade --missing-only
        }
        finally
        {
            Pop-Location
        }
        if ($LASTEXITCODE -ne 0)
        {
            throw "dub upgrade failed with exit code $LASTEXITCODE"
        }
        if (-not (Test-Path $path))
        {
            throw "dentrite $commit not at $path after dub upgrade"
        }
    }
    return $path
}

# dentrite links SDL3.lib, freetype.lib and harfbuzz.lib from deps\ in its
# own package folder, and copies the DLLs there next to the program. FreeType
# and HarfBuzz are built static by its tools\deps.d, so they ship as
# licences only. The pinned source zips go where deps.d looks for its
# downloads, so it downloads nothing.
function Get-DentriteLibraries
{
    Write-Host '==> dentrite libraries...'

    $sdlName = "SDL3-devel-$SDL3Version-VC.zip"
    $sdlZip  = Get-Archive -Name $sdlName -Sha256 $SDL3Sha256 `
        -Url "https://github.com/libsdl-org/SDL/releases/download/release-$SDL3Version/$sdlName"
    Copy-ZipEntry $sdlZip 'lib/x64/SDL3.dll' (Join-Path $BinDir 'SDL3.dll')
    Copy-ZipEntry $sdlZip 'LICENSE.txt' (Join-Path $LicenseDir 'SDL3-LICENSE.txt')

    # Named the way deps.d names its downloads.
    $sources = @(
        @{
            Name = "freetype-$FreetypeVersion.zip"; Sha256 = $FreetypeSha256
            Url  = "https://github.com/freetype/freetype/archive/refs/tags/VER-$($FreetypeVersion.Replace('.', '-')).zip"
            Licenses = @{ 'LICENSE.TXT' = 'FreeType-LICENSE.txt'; 'docs/FTL.TXT' = 'FreeType-FTL.txt' }
        },
        @{
            Name = "harfbuzz-$HarfbuzzVersion.zip"; Sha256 = $HarfbuzzSha256
            Url  = "https://github.com/harfbuzz/harfbuzz/archive/refs/tags/$HarfbuzzVersion.zip"
            Licenses = @{ 'COPYING' = 'HarfBuzz-COPYING.txt' }
        },
        @{
            Name = "zlib-$ZlibVersion.zip"; Sha256 = $ZlibSha256
            Url  = "https://github.com/madler/zlib/archive/refs/tags/v$ZlibVersion.zip"
            Licenses = @{ 'LICENSE' = 'zlib-LICENSE.txt' }
        },
        @{
            Name = "libpng-$LibpngVersion.zip"; Sha256 = $LibpngSha256
            Url  = "https://github.com/pnggroup/libpng/archive/refs/tags/v$LibpngVersion.zip"
            Licenses = @{ 'LICENSE' = 'libpng-LICENSE.txt' }
        }
    )
    $zips = foreach ($source in $sources)
    {
        $zip = Get-Archive -Url $source.Url -Name $source.Name -Sha256 $source.Sha256
        foreach ($entry in $source.Licenses.Keys)
        {
            Copy-ZipEntry $zip $entry (Join-Path $LicenseDir $source.Licenses[$entry])
        }
        $zip
    }

    $dentrite = Find-Dentrite
    $deps     = Join-Path $dentrite 'deps'
    Write-Host "  dentrite at $dentrite"
    New-Item -ItemType Directory -Path $deps -Force | Out-Null

    Copy-ZipEntry $sdlZip 'lib/x64/SDL3.lib' (Join-Path $deps 'SDL3.lib')
    Copy-Item -Path (Join-Path $BinDir 'SDL3.dll'), (Join-Path $BinDir 'SDL3_image.dll') -Destination $deps -Force

    $built = (Test-Path (Join-Path $deps 'freetype.lib')) -and (Test-Path (Join-Path $deps 'harfbuzz.lib'))
    if ($built -and (-not $Force))
    {
        Write-Host "  keeping FreeType and HarfBuzz in $deps"
        return
    }

    $src = Join-Path $deps 'src'
    New-Item -ItemType Directory -Path $src -Force | Out-Null
    Copy-Item -Path $zips -Destination $src -Force

    $dc = Get-Command 'dmd', 'ldc2' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $dc)
    {
        throw 'no dmd or ldc2 on PATH to run deps.d with'
    }

    # From build\, where the compiler leaves its objects.
    Push-Location $WorkDir
    try
    {
        & $dc.Source -run (Join-Path $dentrite 'tools\deps.d') `
            "--freetype=$FreetypeVersion" "--harfbuzz=$HarfbuzzVersion"
        if ($LASTEXITCODE -ne 0)
        {
            throw "deps.d failed with exit code $LASTEXITCODE"
        }
    }
    finally
    {
        Pop-Location
    }

    # Any other zip is one deps.d downloaded itself, unchecked: a dentrite
    # bump moved its zlib or libpng.
    $pinned   = $sources | ForEach-Object { $_.Name }
    $unpinned = Get-ChildItem -Path $src -Filter '*.zip' | Where-Object { $_.Name -notin $pinned }
    if ($unpinned)
    {
        throw "deps.d downloaded $(($unpinned | ForEach-Object { $_.Name }) -join ', '), pin it in this script"
    }

    # Objects and sources, kept out of dub's package cache, which CI caches.
    Remove-Item -Path (Join-Path $deps 'obj'), $src -Recurse -Force
    Write-Host "  built FreeType and HarfBuzz into $deps"
}

function Get-Curl
{
    Write-Host '==> libcurl...'

    $name = "curl-$CurlBuild-win64-mingw.zip"
    $url  = "https://curl.se/windows/dl-$CurlBuild/$name"
    $dir  = Join-Path (Expand-Package (Get-Archive -Url $url -Name $name -Sha256 $CurlSha256)) `
        "curl-$CurlBuild-win64-mingw"

    # Renamed, not copied as-is: ddcurl's dynamic binding looks for exactly
    # "libcurl.dll" on Windows and nothing else, and the archive names it
    # libcurl-x64.dll.
    Copy-Payload (Join-Path $dir 'bin\libcurl-x64.dll') (Join-Path $BinDir 'libcurl.dll')
    Copy-Payload (Join-Path $dir 'COPYING.txt') (Join-Path $LicenseDir 'curl-COPYING.txt')

    # No CA bundle is shipped alongside. These builds use LibreSSL, but are
    # configured with CURL_CA_NATIVE=ON, so libcurl reads the Windows
    # certificate store by default and needs no curl-ca-bundle.crt. The archive
    # ships one for curl.exe's benefit; vrcd never sets CURLOPT_CAINFO.
}

# cl.exe and lib.exe, without needing a Developer Command Prompt: find the
# installation with vswhere (which ships with every VS since 2017 at a fixed
# path) and import what vcvars64.bat sets into this process.
function Import-MsvcEnvironment
{
    if (Get-Command 'cl.exe' -ErrorAction SilentlyContinue)
    {
        return
    }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path $vswhere))
    {
        throw @'
Visual Studio C++ tools not found (no vswhere.exe).
Install "Visual Studio Build Tools" with the "Desktop development with C++"
workload, or run this from a Developer PowerShell. They are needed to compile
sqlite3 into a library for the server to link against.
'@
    }

    # -products '*' quoted: Build Tools are a different product to the IDE, and
    # the default filter would find only the IDE.
    $install = & $vswhere -latest -products '*' `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
        -property installationPath
    if (-not $install)
    {
        throw 'Visual Studio is installed but without the C++ tools (VC.Tools.x86.x64).'
    }

    $vcvars = Join-Path $install 'VC\Auxiliary\Build\vcvars64.bat'
    if (-not (Test-Path $vcvars))
    {
        throw "vcvars64.bat not found under $install"
    }

    Write-Host "  using MSVC from $install"

    # SetEnvironmentVariable rather than Set-Item env:, because some of the
    # names vcvars exports contain parentheses (ProgramFiles(x86)) and would
    # need escaping as a provider path.
    cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
        if ($_ -match '^([^=]+)=(.*)$')
        {
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process')
        }
    }

    if (-not (Get-Command 'cl.exe' -ErrorAction SilentlyContinue))
    {
        throw 'cl.exe still not on PATH after importing the MSVC environment.'
    }
}

# arsd.sqlite does pragma(lib, "sqlite3"), so the linker wants an sqlite3.lib
# whatever we do. Building one from the amalgamation rather than making an
# import library from the official DLL means there is no sqlite3.dll to ship
# and no chance of the server finding somebody else's copy on PATH.
#
# It lands in the repository root rather than under deps\, because that is where
# the linker looks. pragma(lib) becomes /DEFAULTLIB:sqlite3, which link.exe
# resolves against /LIBPATH, then the LIB environment variable, then the working
# directory - and dub runs the compiler from wherever dub itself was invoked,
# which is the root. LIB is not an option: DMD's sc.ini sets it for the linker
# and so overwrites anything we put there. Neither is passing /LIBPATH through
# DFLAGS, since dub splits that on spaces and a path like
# C:\Users\Some Name\vrcd would arrive in pieces.
function Build-Sqlite
{
    Write-Host '==> sqlite3...'

    $lib = Join-Path $RootDir 'sqlite3.lib'
    if ((Test-Path $lib) -and (-not $Force))
    {
        # Named rather than just "up to date", because an sqlite3.lib that was
        # already sitting here is kept: an import library for sqlite3.dll links
        # just as well and fails only at run time, on a machine without the DLL.
        # Pass -Force to replace it.
        Write-Host "  keeping existing $lib"
        return
    }

    $name = "$SqliteAmalgam.zip"
    $url  = "https://sqlite.org/$SqliteYear/$name"
    $dir  = Join-Path (Expand-Package (Get-Archive -Url $url -Name $name -Sha256 $SqliteSha256)) $SqliteAmalgam

    Import-MsvcEnvironment

    Push-Location $dir
    try
    {
        # /MT: DMD and LDC both link the static release CRT (libcmt) on Win64,
        #      and an object built against the DLL CRT would collide with it.
        # SQLITE_ENABLE_COLUMN_METADATA: what Debian and Ubuntu enable, so the
        #      Windows build is not the odd one out if arsd's
        #      sqlite_extended_metadata_available is ever turned on.
        & cl.exe /nologo /c /O2 /MT /DSQLITE_ENABLE_COLUMN_METADATA sqlite3.c
        if ($LASTEXITCODE -ne 0)
        {
            throw "cl.exe failed with exit code $LASTEXITCODE"
        }

        & lib.exe /nologo "/OUT:$lib" sqlite3.obj
        if ($LASTEXITCODE -ne 0)
        {
            throw "lib.exe failed with exit code $LASTEXITCODE"
        }
    }
    finally
    {
        Pop-Location
    }

    Write-Host "  built $lib"
}

New-Directories

Get-SdlImage
Get-AccessKit
Get-DentriteLibraries
Get-Curl
Build-Sqlite

Write-Host ''
Write-Host "Dependencies ready in $Dest"
Get-ChildItem -Path $BinDir, (Join-Path $RootDir 'sqlite3.lib') | ForEach-Object {
    Write-Host ("  {0,-20} {1,10:N0} bytes" -f $_.Name, $_.Length)
}
