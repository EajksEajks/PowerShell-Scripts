#   PowerShell Scripts
#   Copyright (c) 2026 Andrea and Eric DELAGE <Contact@by-EAjks.Com>
#
#   This program is free software: you can redistribute it and/or modify
#   it under the terms of the GNU General Public License as published by
#   the Free Software Foundation, either version 3 of the License, or
#   (at your option) any later version.
#
#   This program is distributed in the hope that it will be useful,
#   but WITHOUT ANY WARRANTY; without even the implied warranty of
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#   GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program.  If not, see <https://www.gnu.org/licenses/>.

<#
.SYNOPSIS
    Export a Git repository, including recursive submodules, to a source tarball.

.DESCRIPTION
    Exports a tag, branch, or full commit SHA into a .tar, .tar.gz, or .tgz
    archive.

    Each submodule is exported at the commit pinned by its parent.

    Features:
      - Recursive submodule support
      - Tag precedence over branches
      - Optional shallow fetching
      - Submodule exclusion patterns
      - Single-repository and CSV list modes
      - Source manifest
      - SHA-256 checksum
      - Temporary workspace cleanup
      - No external tar or gzip dependency

    Git LFS:
      Repositories with detected LFS attributes are rejected. This prevents
      knowingly exporting LFS pointer files instead of actual content.

    CSV columns:
      GitRepositoryURL,GitRef,OutputName,Shallow,ExcludeSubmodule,Force

    Required:
      GitRepositoryURL,GitRef

    Optional:
      OutputName
      Shallow
      ExcludeSubmodule
      Force (true or false; overrides the command-line -Force setting)

    Requires Git 2.30+.

    Supports Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER GitRepositoryURL
    Repository URL or local filesystem path.

.PARAMETER Ref
    Tag, branch, or full commit SHA.

.PARAMETER OutputPath
    Output archive path. Supported extensions: .tar, .tar.gz, .tgz.

.PARAMETER ListFile
    CSV containing repositories to export.

.PARAMETER OutputDirectory
    Destination directory for CSV mode.

.PARAMETER ExcludeSubmodule
    Wildcard patterns matched against full submodule paths.

.PARAMETER Shallow
    Use shallow fetching.

.PARAMETER Jobs
    Maximum parallel submodule update jobs.

.PARAMETER KeepWorkDir
    Preserve temporary workspace for inspection.

.PARAMETER Force
    Overwrite existing archives.

.PARAMETER Help
    Display help.

.EXAMPLE
    .\Export-GitSource.ps1 -GitRepositoryURL https://github.com/org/app.git -Ref v1.0.0

.EXAMPLE
    .\Export-GitSource.ps1 -ListFile .\sources.csv -OutputDirectory D:\drops

.EXAMPLE
    .\Export-GitSource.ps1 git@host:org/app.git main -Shallow
#>

[CmdletBinding(
    DefaultParameterSetName = 'Single',
    SupportsShouldProcess = $true,
    ConfirmImpact = 'Medium'
)]
param(
    [Parameter(ParameterSetName = 'Single', Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$GitRepositoryURL,

    [Parameter(ParameterSetName = 'Single', Position = 1)]
    [ValidateNotNullOrEmpty()]
    [string]$Ref,

    [Parameter(ParameterSetName = 'Single', Position = 2)]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter(ParameterSetName = 'List', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ListFile,

    [Parameter(ParameterSetName = 'List')]
    [string]$OutputDirectory = '.',

    [Parameter(ParameterSetName = 'Help', Mandatory = $true)]
    [Alias('h')]
    [switch]$Help,

    [string[]]$ExcludeSubmodule = @(),

    [switch]$Shallow,

    [ValidateRange(1, 64)]
    [int]$Jobs = 8,

    [switch]$KeepWorkDir,

    [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -ge 7) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$script:GitConfig = @(
    '-c', 'core.autocrlf=false',
    '-c', 'core.eol=lf',
    '-c', 'core.longpaths=true',
    '-c', 'core.quotepath=false'
)


# ============================================================
# Utilities
# ============================================================

function Hide-Credential {
    param([string]$Url)

    if (-not $Url) {
        return ''
    }

    return ($Url -replace '(?<=://)[^/@]+@', '')
}


function Invoke-Git {
    param(
        [string]$Directory,
        [string[]]$Arguments,
        [int[]]$AllowedExitCodes = @(0)
    )

    $command = @($script:GitConfig) +
               @('-C', $Directory) +
               @($Arguments)

    & git @command

    $exitCode = $LASTEXITCODE

    if ($AllowedExitCodes -notcontains $exitCode) {
        $safeArguments = @(
            foreach ($argument in $Arguments) {
                Hide-Credential $argument
            }
        )

        throw (
            "Git failed (exit code {0}): git {1}" -f
            $exitCode,
            ($safeArguments -join ' ')
        )
    }
}


function Assert-GitVersion {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw 'Git was not found in PATH.'
    }

    $versionText = & git --version

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to determine Git version.'
    }

    if ($versionText -notmatch '(\d+)\.(\d+)\.(\d+)') {
        throw "Unrecognized Git version: $versionText"
    }

    $version = New-Object System.Version(
        [int]$Matches[1],
        [int]$Matches[2],
        [int]$Matches[3]
    )

    if ($version -lt [version]'2.30.0') {
        throw "Git 2.30+ is required. Found $version."
    }
}


function Get-RepositoryName {
    param([string]$Url)

    $name = (
        ($Url.TrimEnd('/', '\') -split '[/\\:]')[-1]
    ) -replace '\.git$', ''

    $name = $name -replace '[^\w.-]', '_'

    if (-not $name -or $name -eq '.' -or $name -eq '..') {
        throw "Invalid repository name derived from '$Url'."
    }

    return $name
}


function Get-RepositoryOutputName {
    param([string]$Url)

    $hostName = ''
    $path = ''

    if ($Url -match '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
        $uri = New-Object Uri($Url)
        $hostName = $uri.Host
        $path = $uri.AbsolutePath
    }
    elseif ($Url -match '^[^/\\:]+@(?<host>[^:]+):(?<path>.+)$') {
        $hostName = $Matches.host
        $path = $Matches.path
    }
    else {
        return (Get-RepositoryName $Url)
    }

    $path = $path.Trim('/', '\') -replace '\.git$', ''
    $parts = @($hostName) + @(
        $path -split '[/\\]' |
        Where-Object { $_ }
    )
    $name = (
        $parts |
        ForEach-Object { $_ -replace '[^\w.-]', '_' }
    ) -join '+'

    if (-not $name) {
        throw "Invalid repository URL '$Url'."
    }

    return $name.ToLowerInvariant()
}


function Get-SafeRefName {
    param([string]$Ref)

    $name = $Ref -replace '[^\w.-]', '_'

    if (-not $name -or $name -eq '.' -or $name -eq '..') {
        throw "Invalid reference name '$Ref'."
    }

    return $name
}


function Get-Field {
    param(
        [psobject]$Row,
        [string]$Name
    )

    $property = $Row.PSObject.Properties[$Name]

    if ($null -eq $property -or $null -eq $property.Value) {
        return ''
    }

    return ([string]$property.Value).Trim()
}


function ConvertTo-Boolean {
    param(
        [string]$Value,
        [bool]$Default = $false
    )

    if (-not $Value) {
        return $Default
    }

    switch ($Value.Trim().ToLowerInvariant()) {
        'true'  { return $true }
        'false' { return $false }
        'yes'   { return $true }
        'no'    { return $false }
        '1'     { return $true }
        '0'     { return $false }

        default {
            throw "Invalid boolean value '$Value'."
        }
    }
}


function Resolve-OutputPath {
    param([string]$Path)

    return $ExecutionContext.SessionState.Path.
        GetUnresolvedProviderPathFromPSPath($Path)
}


# ============================================================
# Git reference resolution
# ============================================================

function Resolve-GitReference {
    param(
        [string]$Directory,
        [string]$Ref
    )

    $remoteRefs = @(
        Invoke-Git $Directory @(
            'ls-remote',
            '--refs',
            'origin',
            "refs/tags/$Ref",
            "refs/heads/$Ref"
        ) |
        ForEach-Object {
            ($_ -split "`t")[1]
        }
    )

    if ($remoteRefs -ccontains "refs/tags/$Ref") {
        if ($remoteRefs -ccontains "refs/heads/$Ref") {
            Write-Warning "'$Ref' is both a tag and branch; using the tag."
        }

        return [pscustomobject]@{
            FetchSpec = "+refs/tags/${Ref}:refs/tags/$Ref"
            Target    = "refs/tags/$Ref"
            Type      = 'Tag'
        }
    }

    if ($remoteRefs -ccontains "refs/heads/$Ref") {
        return [pscustomobject]@{
            FetchSpec = "+refs/heads/${Ref}:refs/remotes/origin/$Ref"
            Target    = "refs/remotes/origin/$Ref"
            Type      = 'Branch'
        }
    }

    if ($Ref -match '^([0-9a-f]{40}|[0-9a-f]{64})$') {
        return [pscustomobject]@{
            FetchSpec = $Ref
            Target    = $Ref
            Type      = 'Commit'
        }
    }

    throw "No tag or branch named '$Ref' was found."
}


function Initialize-Repository {
    param(
        [string]$Directory,
        [string]$RepositoryUrl,
        [string]$Ref,
        [bool]$UseShallow
    )

    Invoke-Git $Directory @('init', '--quiet') | Out-Null

    Invoke-Git $Directory @(
        'remote',
        'add',
        'origin',
        $RepositoryUrl
    ) | Out-Null

    $resolved = Resolve-GitReference `
        -Directory $Directory `
        -Ref $Ref

    $fetch = @('fetch')

    if ($UseShallow) {
        $fetch += @('--depth', '1', '--no-tags')
    }
    else {
        $fetch += '--tags'
    }

    $fetch += @('origin', $resolved.FetchSpec)

    Invoke-Git $Directory $fetch | Out-Host

    Invoke-Git $Directory @(
        'checkout',
        '--quiet',
        '--detach',
        "$($resolved.Target)^{commit}"
    ) | Out-Null

    $commit = (
        Invoke-Git $Directory @('rev-parse', 'HEAD')
    ).Trim()

    return [pscustomobject]@{
        Commit = $commit
        Type   = $resolved.Type
    }
}


# ============================================================
# Attributes and LFS safety
# ============================================================

function Disable-ExportIgnore {
    param([string]$Directory)

    $attributesPath = (
        Invoke-Git $Directory @(
            'rev-parse',
            '--git-path',
            'info/attributes'
        )
    ).Trim()

    if (-not [IO.Path]::IsPathRooted($attributesPath)) {
        $attributesPath = Join-Path $Directory $attributesPath
    }

    $parent = Split-Path -Parent $attributesPath

    [void][IO.Directory]::CreateDirectory($parent)

    [IO.File]::WriteAllText(
        $attributesPath,
        "* -export-ignore`n",
        [Text.Encoding]::ASCII
    )
}


function Assert-NoGitLfs {
    param([string]$Directory)

    $attributes = @(
        Invoke-Git $Directory @(
            'ls-files',
            '--',
            '.gitattributes',
            '**/.gitattributes'
        )
    )

    foreach ($attributeFile in $attributes) {
        $content = @(
            Invoke-Git $Directory @(
                'show',
                "HEAD:$attributeFile"
            )
        )

        foreach ($line in $content) {
            if ($line -match '(^|\s)filter=lfs(\s|$)') {
                throw (
                    "Git LFS attributes detected in '{0}'. " +
                    "LFS materialization is not implemented; " +
                    "export stopped to avoid pointer files."
                ) -f $Directory
            }
        }
    }
}


# ============================================================
# Recursive submodules
# ============================================================

function Update-Submodules {
    param(
        [string]$Directory,
        [string]$Prefix,
        [string[]]$Excluded,
        [bool]$UseShallow,
        [int]$ParallelJobs
    )

    $entries = @(
        Invoke-Git $Directory @(
            'ls-files',
            '--stage'
        )
    )

    foreach ($entry in $entries) {
        if ($entry -notmatch '^160000\s+([0-9a-f]+)\s+\d+\t(.+)$') {
            continue
        }

        $expectedCommit = $Matches[1]
        $path = $Matches[2]
        $fullPath = "$Prefix$path"

        $skip = $false

        foreach ($pattern in $Excluded) {
            if ($fullPath -like $pattern) {
                $skip = $true
                break
            }
        }

        if ($skip) {
            Write-Warning "Excluded submodule: $fullPath"
            continue
        }

        Write-Host "==> Submodule: $fullPath" `
            -ForegroundColor Cyan

        $arguments = @(
            'submodule',
            'update',
            '--init',
            '--checkout',
            '--jobs',
            "$ParallelJobs"
        )

        if ($UseShallow) {
            $arguments += @('--depth', '1')
        }

        $arguments += @('--', $path)

        Invoke-Git $Directory $arguments | Out-Host

        $subDirectory = Join-Path $Directory $path

        $actualCommit = (
            Invoke-Git $subDirectory @(
                'rev-parse',
                'HEAD'
            )
        ).Trim()

        if ($actualCommit -ne $expectedCommit) {
            throw (
                "Submodule '$fullPath' is at $actualCommit " +
                "but parent expects $expectedCommit."
            )
        }

        Disable-ExportIgnore $subDirectory
        Assert-NoGitLfs $subDirectory

        $url = (
            Invoke-Git $subDirectory @(
                'config',
                '--get',
                'remote.origin.url'
            )
        ).Trim()

        [pscustomobject]@{
            Path   = $fullPath
            Dir    = $subDirectory
            Commit = $actualCommit
            Url    = Hide-Credential $url
        }

        Update-Submodules `
            -Directory $subDirectory `
            -Prefix "$fullPath/" `
            -Excluded $Excluded `
            -UseShallow $UseShallow `
            -ParallelJobs $ParallelJobs
    }
}


# ============================================================
# Tar stream handling
# ============================================================

function Read-Exact {
    param(
        [IO.Stream]$Stream,
        [byte[]]$Buffer,
        [int]$Count
    )

    $offset = 0

    while ($offset -lt $Count) {
        $read = $Stream.Read(
            $Buffer,
            $offset,
            $Count - $offset
        )

        if ($read -le 0) {
            throw 'Unexpected end of tar stream.'
        }

        $offset += $read
    }
}


function Get-TarEntrySize {
    param([byte[]]$Header)

    if ($Header[124] -band 0x80) {
        throw 'Base-256 tar entry sizes are not supported.'
    }

    $text = [Text.Encoding]::ASCII.GetString(
        $Header,
        124,
        12
    ).Trim([char]0, ' ')

    if (-not $text) {
        return [long]0
    }

    try {
        $size = [Convert]::ToInt64($text, 8)
    }
    catch {
        throw "Invalid tar entry size '$text'."
    }

    if ($size -lt 0) {
        throw 'Negative tar entry size.'
    }

    return $size
}


function Add-TarContent {
    param(
        [string]$TarFile,
        [IO.Stream]$Destination
    )

    $source = [IO.File]::OpenRead($TarFile)

    try {
        $header = New-Object byte[] 512
        $buffer = New-Object byte[] 1048576

        while ($source.Position -lt $source.Length) {
            Read-Exact `
                -Stream $source `
                -Buffer $header `
                -Count 512

            $isZero = $true

            foreach ($byte in $header) {
                if ($byte -ne 0) {
                    $isZero = $false
                    break
                }
            }

            if ($isZero) {
                break
            }

            $size = Get-TarEntrySize $header

            if ($size -gt ([long]::MaxValue - 511)) {
                throw 'Tar entry size exceeds supported range.'
            }

            [long]$remaining = (
                [long][math]::Floor(($size + 511) / 512.0)
            ) * 512

            if ($remaining -gt ($source.Length - $source.Position)) {
                throw "Truncated tar archive: $TarFile"
            }

            # Preserve the complete header, including PAX entries.
            $Destination.Write($header, 0, 512)

            while ($remaining -gt 0) {
                $count = [int][math]::Min(
                    $remaining,
                    $buffer.Length
                )

                $read = $source.Read(
                    $buffer,
                    0,
                    $count
                )

                if ($read -le 0) {
                    throw "Truncated tar archive: $TarFile"
                }

                $Destination.Write($buffer, 0, $read)
                $remaining -= $read
            }
        }
    }
    finally {
        $source.Dispose()
    }
}


function Write-CombinedArchive {
    param(
        [string[]]$Parts,
        [string]$OutputPath,
        [bool]$Compress
    )

    $fileStream = [IO.File]::Create($OutputPath)
    $stream = $fileStream

    try {
        if ($Compress) {
            $stream = New-Object IO.Compression.GZipStream(
                $fileStream,
                [IO.Compression.CompressionLevel]::Optimal
            )
        }

        foreach ($part in $Parts) {
            Add-TarContent `
                -TarFile $part `
                -Destination $stream
        }

        $endMarker = New-Object byte[] 1024

        $stream.Write(
            $endMarker,
            0,
            $endMarker.Length
        )
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }

        if (
            $null -ne $fileStream -and
            -not [object]::ReferenceEquals($stream, $fileStream)
        ) {
            $fileStream.Dispose()
        }
    }
}


# ============================================================
# Export one repository
# ============================================================

function Export-Repository {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [string]$RepositoryUrl,
        [string]$Ref,
        [string]$OutputPath,
        [string[]]$Excluded = @(),
        [bool]$UseShallow = $false,
        [switch]$Force
    )

    if (-not $RepositoryUrl -or -not $Ref) {
        throw 'RepositoryUrl and Ref are required.'
    }

    if (Test-Path -LiteralPath $RepositoryUrl) {
        $RepositoryUrl = (
            Resolve-Path -LiteralPath $RepositoryUrl
        ).ProviderPath
    }

    $repoName = Get-RepositoryName $RepositoryUrl
    $safeRef = Get-SafeRefName $Ref
    $rootName = "$repoName-$safeRef"

    if (-not $OutputPath) {
        $outputName = Get-RepositoryOutputName $RepositoryUrl
        $OutputPath = "$($outputName)_$safeRef.tar.gz"
    }

    $OutputPath = Resolve-OutputPath $OutputPath

    if ($OutputPath -notmatch '\.(tar|tar\.gz|tgz)$') {
        throw 'Output must end in .tar, .tar.gz or .tgz.'
    }

    if ((Test-Path -LiteralPath $OutputPath) -and -not $Force) {
        throw "Output already exists: $OutputPath"
    }

    if (-not $PSCmdlet.ShouldProcess(
        $OutputPath,
        "Export '$Ref' from $(Hide-Credential $RepositoryUrl)"
    )) {
        return
    }

    $compress = $OutputPath -match '\.(tar\.gz|tgz)$'

    $outputDirectory = Split-Path -Parent $OutputPath

    [void][IO.Directory]::CreateDirectory($outputDirectory)

    $workDir = Join-Path `
        ([IO.Path]::GetTempPath()) `
        ('git-export-' + [guid]::NewGuid().ToString('N'))

    $repoDir = Join-Path $workDir 'repository'

    [void][IO.Directory]::CreateDirectory($repoDir)

    $partial = Join-Path `
        $outputDirectory `
        ('.' + [IO.Path]::GetFileName($OutputPath) +
         '.' + [guid]::NewGuid().ToString('N') + '.partial')

    try {
        Write-Host (
            "==> Fetching {0} from {1}" -f
            $Ref,
            (Hide-Credential $RepositoryUrl)
        ) -ForegroundColor Cyan

        $resolved = Initialize-Repository `
            -Directory $repoDir `
            -RepositoryUrl $RepositoryUrl `
            -Ref $Ref `
            -UseShallow $UseShallow

        Disable-ExportIgnore $repoDir
        Assert-NoGitLfs $repoDir

        $submodules = @(
            Update-Submodules `
                -Directory $repoDir `
                -Prefix '' `
                -Excluded $Excluded `
                -UseShallow $UseShallow `
                -ParallelJobs $Jobs
        )

        # ----------------------------------------------------
        # Manifest
        # ----------------------------------------------------

        $manifest = @(
            "repository: $(Hide-Credential $RepositoryUrl)"
            "ref: $Ref"
            "ref-type: $($resolved.Type)"
            "commit: $($resolved.Commit)"
            "shallow: $UseShallow"
            ''
            'submodules (path, commit, url):'
        )

        foreach ($submodule in $submodules) {
            $manifest += (
                "{0} {1} {2}" -f
                $submodule.Path,
                $submodule.Commit,
                $submodule.Url
            )
        }

        foreach ($pattern in $Excluded) {
            $manifest += "excluded pattern: $pattern"
        }

        $manifestFile = Join-Path `
            $workDir `
            'SOURCE_MANIFEST.txt'

        [IO.File]::WriteAllText(
            $manifestFile,
            ($manifest -join "`n") + "`n",
            (New-Object Text.UTF8Encoding($false))
        )

        # ----------------------------------------------------
        # Create Git archives
        # ----------------------------------------------------

        $repositories = @(
            [pscustomobject]@{
                Path = ''
                Dir  = $repoDir
            }
        ) + $submodules

        $parts = @()

        foreach ($repository in $repositories) {
            $part = Join-Path `
                $workDir `
                ("part-{0}.tar" -f $parts.Count)

            $prefix = if ($repository.Path) {
                "$rootName/$($repository.Path)/"
            }
            else {
                "$rootName/"
            }

            $arguments = @(
                'archive',
                '--format=tar',
                "--prefix=$prefix",
                '-o',
                $part
            )

            if (-not $repository.Path) {
                $arguments += "--add-file=$manifestFile"
            }

            $arguments += 'HEAD'

            Invoke-Git $repository.Dir $arguments | Out-Null

            $parts += $part
        }

        # ----------------------------------------------------
        # Combine and optionally compress
        # ----------------------------------------------------

        Write-Host '==> Creating archive' `
            -ForegroundColor Cyan

        Write-CombinedArchive `
            -Parts $parts `
            -OutputPath $partial `
            -Compress $compress

        if (-not (Test-Path -LiteralPath $partial)) {
            throw 'Archive was not created.'
        }

        if ((Get-Item -LiteralPath $partial).Length -eq 0) {
            throw 'Archive is empty.'
        }

        # ----------------------------------------------------
        # Publish archive
        # ----------------------------------------------------

        Move-Item `
            -LiteralPath $partial `
            -Destination $OutputPath `
            -Force

        $hash = (
            Get-FileHash `
                -LiteralPath $OutputPath `
                -Algorithm SHA256
        ).Hash.ToLowerInvariant()

        $checksumPath = "$OutputPath.sha256"

        $checksumText = "{0}  {1}`n" -f `
            $hash,
            (Split-Path -Leaf $OutputPath)

        [IO.File]::WriteAllText(
            $checksumPath,
            $checksumText,
            [Text.Encoding]::ASCII
        )

        Write-Host (
            "==> Export complete: {0} ({1} submodules)" -f
            $OutputPath,
            $submodules.Count
        ) -ForegroundColor Green

        Get-Item -LiteralPath $OutputPath
    }
    finally {
        if (Test-Path -LiteralPath $partial) {
            try {
                Remove-Item `
                    -LiteralPath $partial `
                    -Force `
                    -ErrorAction Stop
            }
            catch {
                Write-Warning (
                    "Could not remove partial archive '{0}': {1}" -f
                    $partial,
                    $_.Exception.Message
                )
            }
        }

        if ($KeepWorkDir) {
            Write-Host "Workspace retained: $workDir"
        }
        else {
            try {
                Remove-Item `
                    -LiteralPath $workDir `
                    -Recurse `
                    -Force `
                    -ErrorAction Stop
            }
            catch {
                Write-Warning (
                    "Could not remove temporary workspace '{0}': {1}" -f
                    $workDir,
                    $_.Exception.Message
                )
            }
        }
    }
}


# ============================================================
# CSV list mode
# ============================================================

function Export-List {
    $lines = @(
        Get-Content `
            -LiteralPath $ListFile `
            -Encoding UTF8 |
        Where-Object {
            $_ -notmatch '^\s*(#|$)'
        }
    )

    $rows = @($lines | ConvertFrom-Csv)

    if (-not $rows) {
        throw "No entries found in '$ListFile'."
    }

    foreach ($column in @('GitRepositoryURL', 'GitRef')) {
        if (-not $rows[0].PSObject.Properties[$column]) {
            throw "CSV is missing required column '$column'."
        }
    }

    $hasForceColumn = $null -ne $rows[0].PSObject.Properties['Force']
    $directory = Resolve-OutputPath $OutputDirectory

    $claimed = @{}

    foreach ($row in $rows) {
        $url = Get-Field $row 'GitRepositoryURL'
        $ref = Get-Field $row 'GitRef'

        $result = [pscustomobject]@{
            Status  = ''
            Url     = Hide-Credential $url
            Ref     = $ref
            Output  = ''
            Message = ''
        }

        try {
            if (-not $url -or -not $ref) {
                throw 'GitRepositoryURL and GitRef are required.'
            }

            $rowForce = [bool]$Force

            if ($hasForceColumn) {
                $forceValue = (Get-Field $row 'Force').ToLowerInvariant()

                switch ($forceValue) {
                    'true'  { $rowForce = $true }
                    'false' { $rowForce = $false }

                    default {
                        throw (
                            "Invalid Force value '$forceValue'. " +
                            "Expected 'true' or 'false'."
                        )
                    }
                }
            }

            $name = Get-Field $row 'OutputName'

            if (-not $name) {
                $name = "{0}--{1}.tgz" -f `
                    (Get-RepositoryOutputName $url),
                    (Get-SafeRefName $ref)
            }

            if (
                [IO.Path]::IsPathRooted($name) -or
                $name -match '[/\\]' -or
                $name -eq '.' -or
                $name -eq '..'
            ) {
                throw "Invalid OutputName '$name'."
            }

            if ($name -notmatch '\.(tar|tar\.gz|tgz)$') {
                throw "Invalid archive extension: $name"
            }

            $result.Output = Join-Path $directory $name

            $key = $result.Output.ToLowerInvariant()

            if ($claimed.ContainsKey($key)) {
                throw "Duplicate output path: $($result.Output)"
            }

            $claimed[$key] = $true

            if (
                (Test-Path -LiteralPath $result.Output) -and
                -not $rowForce
            ) {
                $result.Status = 'Skipped'
                $result.Message = 'Output already exists.'

                Write-Host (
                    "--- Skipped: {0}" -f $result.Output
                ) -ForegroundColor DarkGray
            }
            else {
                $rowExclusions = @(
                    (Get-Field $row 'ExcludeSubmodule') -split ';' |
                    ForEach-Object { $_.Trim() } |
                    Where-Object { $_ }
                )

                $excluded = @($ExcludeSubmodule) + $rowExclusions

                $rowShallow = ConvertTo-Boolean `
                    -Value (Get-Field $row 'Shallow') `
                    -Default ([bool]$Shallow)

                $exportResult = Export-Repository `
                    -RepositoryUrl $url `
                    -Ref $ref `
                    -OutputPath $result.Output `
                    -Excluded $excluded `
                    -UseShallow $rowShallow `
                    -Force:$rowForce

                if ($null -eq $exportResult) {
                    $result.Status = 'Skipped'
                    $result.Message = 'Operation was not approved.'
                }
                else {
                    $result.Status = 'Exported'
                }
            }
        }
        catch {
            $result.Status = 'Failed'
            $result.Message = $_.Exception.Message

            Write-Warning (
                "{0} [{1}]: {2}" -f
                $result.Url,
                $ref,
                $result.Message
            )
        }

        $result
    }
}


# ============================================================
# Entry point
# ============================================================

if (
    $Help -or
    (
        $PSCmdlet.ParameterSetName -eq 'Single' -and
        -not $GitRepositoryURL
    )
) {
    Get-Help $PSCommandPath -Detailed |
        Out-String |
        Write-Host

    return
}

Assert-GitVersion

if ($PSCmdlet.ParameterSetName -eq 'List') {
    $results = @(Export-List)

    $results

    $failed = @(
        $results |
        Where-Object { $_.Status -eq 'Failed' }
    ).Count

    Write-Host (
        "==> {0} entries, {1} failed" -f
        $results.Count,
        $failed
    )

    if ($failed -gt 0) {
        exit 1
    }
}
else {
    if (-not $Ref) {
        throw 'Ref is required. Use -Help for usage.'
    }

    Export-Repository `
        -RepositoryUrl $GitRepositoryURL `
        -Ref $Ref `
        -OutputPath $OutputPath `
        -Excluded $ExcludeSubmodule `
        -UseShallow ([bool]$Shallow) `
        -Force:$Force
}