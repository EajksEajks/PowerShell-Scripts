<#
.SYNOPSIS
    Export a git tag, branch or commit, with all submodules (recursive), to a source tarball.

.DESCRIPTION
    1. Fetches the requested ref into a temporary work directory.
    2. Initialises and updates every submodule, recursively, at the commit pinned by its parent.
    3. Archives each repository with 'git archive' and merges the results into one tarball.

    Content comes from git objects, not from the file system, so executable bits, symlinks
    and line endings stay correct even when the script runs on Windows.
    'export-ignore' attributes are overridden so that no tracked file is left out.
    A SOURCE_MANIFEST.txt file records every repository URL and commit.

    Two modes:
      Single : -RepositoryUrl and -Ref on the command line.
      List   : -ListFile, a CSV processed one row at a time. A row is skipped when its
               tarball already exists in -OutputDirectory (-Force rebuilds it).
               A failed row does not stop the others; the exit code is then 1.

    List file: CSV with a header line. Blank lines and lines starting with # are ignored.
      Url,Ref                  required
      OutputName               optional, default <repo>-<ref>.tgz
      Shallow                  optional, true or false
      ExcludeSubmodule         optional, wildcards separated by ';'

      Url,Ref,OutputName,Shallow,ExcludeSubmodule
      https://github.com/org/app.git,v1.2.0,,,
      git@host:org/lib.git,main,lib-nightly.tgz,true,docs/*;tests/*

    Run with -Help (or -h, or no argument) to display this help.

    Requires: git 2.30+ (git-lfs too if the sources use LFS). No external tar or gzip.
    Runs on Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER Help
    Display this help.
.PARAMETER ListFile
    CSV file listing the exports to process (see DESCRIPTION).
.PARAMETER OutputDirectory
    Where list mode looks for and writes tarballs. Default: current directory.
.PARAMETER RepositoryUrl
    URL or path of the repository.
.PARAMETER Ref
    Tag, branch, or full commit SHA. A tag wins over a branch of the same name.
.PARAMETER OutputPath
    .tar.gz, .tgz or .tar file. Default: .\<repo>-<ref>.tar.gz
.PARAMETER ExcludeSubmodule
    Wildcards matched against submodule paths from the top level, e.g. 'third_party/docs*'.
.PARAMETER Shallow
    Fetch with depth 1 (faster; no 'git describe' information in the manifest).
.PARAMETER Jobs
    Parallel fetch jobs.
.PARAMETER KeepWorkDir
    Keep the temporary clone for inspection.
.PARAMETER Force
    Overwrite an existing output file.

.EXAMPLE
    .\Export-GitSource.ps1 -RepositoryUrl https://github.com/org/project.git -Ref v1.2.0
.EXAMPLE
    .\Export-GitSource.ps1 -ListFile .\sources.csv -OutputDirectory D:\drops
.EXAMPLE
    .\Export-GitSource.ps1 git@host:org/project.git main -OutputPath D:\drops\src.tar.gz -Shallow
#>
[CmdletBinding(DefaultParameterSetName = 'Single')]
param(
    [Parameter(ParameterSetName = 'Single', Position = 0)][string]$RepositoryUrl,
    [Parameter(ParameterSetName = 'Single', Position = 1)][string]$Ref,
    [Parameter(ParameterSetName = 'Single', Position = 2)][string]$OutputPath,
    [Parameter(ParameterSetName = 'List', Mandatory)][string]$ListFile,
    [Parameter(ParameterSetName = 'List')][string]$OutputDirectory = '.',
    [Parameter(ParameterSetName = 'Help', Mandatory)][Alias('h')][switch]$Help,
    [string[]]$ExcludeSubmodule = @(),
    [switch]$Shallow,
    [ValidateRange(1, 64)][int]$Jobs = 8,
    [switch]$KeepWorkDir,
    [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false   # exit codes are checked explicitly

# Applied to every git call (and inherited by git's own child processes)
$script:GitConfig = @(
    '-c', 'core.autocrlf=false', '-c', 'core.eol=lf',
    '-c', 'core.longpaths=true', '-c', 'core.quotepath=false'
)

function Invoke-Git {
    param([string]$Dir, [string[]]$Arguments, [int[]]$OkExitCodes = @(0))
    $all = $script:GitConfig + @('-C', $Dir) + $Arguments
    & git @all
    if ($OkExitCodes -notcontains $LASTEXITCODE) {
        throw "git $($Arguments -join ' ') failed in '$Dir' (exit code $LASTEXITCODE)"
    }
}

function Hide-Credential([string]$Url) { $Url -replace '(?<=://)[^/@]+@', '' }

# Keep 'export-ignore' from silently dropping files needed to build
function Disable-ExportIgnore([string]$Dir) {
    $file = "$(Invoke-Git $Dir 'rev-parse', '--git-path', 'info/attributes')"
    if (-not [IO.Path]::IsPathRooted($file)) { $file = Join-Path $Dir $file }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $file))
    [IO.File]::WriteAllText($file, "* -export-ignore`n")
}

# Detect LFS usage and download the objects for HEAD
function Get-LfsObject([string]$Dir) {
    $hit = Invoke-Git $Dir @('grep', '-l', 'filter=lfs', 'HEAD', '--', '.gitattributes', '**/.gitattributes') -OkExitCodes 0, 1
    if (-not $hit) { return }
    if (-not (Get-Command git-lfs -ErrorAction SilentlyContinue)) {
        throw "'$Dir' uses Git LFS but git-lfs is not installed. The tarball would be incomplete."
    }
    Invoke-Git $Dir 'lfs', 'fetch', 'origin', 'HEAD' | Out-Host
    if ($script:GitConfig -notcontains 'filter.lfs.required=true') {
        $script:GitConfig += @(
            '-c', 'filter.lfs.smudge=git-lfs smudge -- %f',
            '-c', 'filter.lfs.process=git-lfs filter-process',
            '-c', 'filter.lfs.required=true'
        )
    }
}

# Walk the gitlinks (mode 160000) of a repository, depth first
function Update-Submodule {
    param([string]$Dir, [string]$Prefix)
    $links = @(Invoke-Git $Dir 'ls-files', '--stage' |
        Where-Object { $_ -like '160000 *' } |
        ForEach-Object { ($_ -split "`t", 2)[1] })

    foreach ($path in $links) {
        $full = "$Prefix$path"
        if ($ExcludeSubmodule | Where-Object { $full -like $_ }) {
            Write-Warning "Excluded submodule: $full"
            continue
        }
        Write-Host "==> Submodule $full" -ForegroundColor Cyan
        $update = @('submodule', 'update', '--init', '--checkout', '--jobs', "$Jobs")
        if ($Shallow) { $update += @('--depth', '1') }
        Invoke-Git $Dir ($update + @('--', $path)) | Out-Host

        $sub = Join-Path $Dir $path
        Disable-ExportIgnore $sub
        Get-LfsObject $sub
        [pscustomobject]@{
            Path   = $full
            Dir    = $sub
            Commit = "$(Invoke-Git $sub 'rev-parse', 'HEAD')"
            Url    = Hide-Credential "$(Invoke-Git $sub 'config', '--get', 'remote.origin.url')"
        }
        Update-Submodule -Dir $sub -Prefix "$full/"
    }
}

# Copy the entries of one tar file into an open stream, without its end-of-archive blocks
function Add-TarContent {
    param([string]$TarFile, [IO.Stream]$Destination)
    $source = [IO.File]::OpenRead($TarFile)
    try {
        $header = New-Object byte[] 512
        $buffer = New-Object byte[] 1048576
        while ($source.Read($header, 0, 512) -eq 512) {
            if (-not ($header | Where-Object { $_ -ne 0 } | Select-Object -First 1)) { break }

            if ($header[124] -band 0x80) {                 # base-256 size (files >= 8 GB)
                [long]$size = 0
                foreach ($i in 125..135) { $size = $size * 256 + $header[$i] }
            }
            else {
                $text = [Text.Encoding]::ASCII.GetString($header, 124, 12).Trim([char]0, ' ')
                [long]$size = if ($text) { [Convert]::ToInt64($text, 8) } else { 0 }
            }
            [long]$remaining = [math]::Ceiling($size / 512) * 512

            $isGlobalHeader = $header[156] -eq [byte][char]'g'
            if (-not $isGlobalHeader) { $Destination.Write($header, 0, 512) }
            while ($remaining -gt 0) {
                $read = $source.Read($buffer, 0, [int][math]::Min($remaining, $buffer.Length))
                if ($read -le 0) { throw "Truncated tar file: $TarFile" }
                if (-not $isGlobalHeader) { $Destination.Write($buffer, 0, $read) }
                $remaining -= $read
            }
        }
    }
    finally { $source.Dispose() }
}

# Export one repository/ref to one tarball
function Export-Repository {
    param(
        [string]$RepositoryUrl, [string]$Ref, [string]$OutputPath,
        [string[]]$ExcludeSubmodule = @(), [bool]$Shallow
    )
    $baseConfig = $script:GitConfig          # LFS settings must not leak to the next export

    # Local paths must be absolute because git runs from the work directory
    if (Test-Path -LiteralPath $RepositoryUrl) {
        $RepositoryUrl = (Resolve-Path -LiteralPath $RepositoryUrl).ProviderPath
    }

    $repoName = (($RepositoryUrl.TrimEnd('/', '\') -split '[/\\:]')[-1]) -replace '\.git$', ''
    $rootName = "$repoName-$($Ref -replace '[^\w.\-]', '_')"
    if (-not $OutputPath) { $OutputPath = "$rootName.tar.gz" }
    $OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    if ($OutputPath -notmatch '\.(tar|tar\.gz|tgz)$') { throw 'OutputPath must end in .tar, .tar.gz or .tgz' }
    if ((Test-Path -LiteralPath $OutputPath) -and -not $Force) { throw "'$OutputPath' exists. Use -Force." }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $OutputPath))

    $workDir = Join-Path ([IO.Path]::GetTempPath()) ('gx-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $repoDir = Join-Path $workDir 'src'
    $partial = "$OutputPath.partial"
    [void][IO.Directory]::CreateDirectory($repoDir)

    try {
        Write-Host "==> Fetching $Ref from $(Hide-Credential $RepositoryUrl)" -ForegroundColor Cyan
        Invoke-Git $repoDir 'init', '--quiet' | Out-Host
        Invoke-Git $repoDir 'remote', 'add', 'origin', $RepositoryUrl   # base for relative submodule URLs

        $remoteRefs = @(Invoke-Git $repoDir 'ls-remote', '--refs', 'origin', "refs/tags/$Ref", "refs/heads/$Ref" |
            ForEach-Object { ($_ -split "`t")[1] })

        if ($remoteRefs -ccontains "refs/tags/$Ref") {
            if ($remoteRefs -ccontains "refs/heads/$Ref") { Write-Warning "'$Ref' is a tag and a branch; using the tag." }
            $refSpec = "+refs/tags/${Ref}:refs/tags/$Ref"
            $target = "refs/tags/$Ref"
        }
        elseif ($remoteRefs -ccontains "refs/heads/$Ref") {
            $refSpec = "+refs/heads/${Ref}:refs/remotes/origin/$Ref"
            $target = "refs/remotes/origin/$Ref"
        }
        elseif ($Ref -match '^([0-9a-f]{40}|[0-9a-f]{64})$') {
            $refSpec = $Ref
            $target = $Ref
        }
        else { throw "No tag or branch named '$Ref' (commits need the full SHA)." }

        $fetch = @('fetch')
        if ($Shallow) { $fetch += @('--depth', '1', '--no-tags') } else { $fetch += '--tags' }
        Invoke-Git $repoDir ($fetch + @('origin', $refSpec)) | Out-Host
        Invoke-Git $repoDir 'checkout', '--quiet', '--detach', "$target^{commit}" | Out-Host
        Disable-ExportIgnore $repoDir
        Get-LfsObject $repoDir

        $commit = "$(Invoke-Git $repoDir 'rev-parse', 'HEAD')"
        $submodules = @(Update-Submodule -Dir $repoDir -Prefix '')

        $manifest = @(
            "repository: $(Hide-Credential $RepositoryUrl)"
            "ref:        $Ref"
            "commit:     $commit"
        )
        if (-not $Shallow) {
            $manifest += "describe:   $(Invoke-Git $repoDir 'describe', '--tags', '--always')"
        }
        $manifest += ''
        $manifest += 'submodules (path, commit, url):'
        foreach ($s in $submodules) { $manifest += "$($s.Path)  $($s.Commit)  $($s.Url)" }
        foreach ($pattern in $ExcludeSubmodule) { $manifest += "excluded pattern: $pattern" }
        $manifestFile = Join-Path $workDir 'SOURCE_MANIFEST.txt'
        [IO.File]::WriteAllText($manifestFile, ($manifest -join "`n") + "`n")

        Write-Host '==> Creating tarball' -ForegroundColor Cyan
        $parts = @()
        $repos = @([pscustomobject]@{ Path = ''; Dir = $repoDir }) + $submodules
        foreach ($repo in $repos) {
            $part = Join-Path $workDir "part$($parts.Count).tar"
            $prefix = if ($repo.Path) { "$rootName/$($repo.Path)/" } else { "$rootName/" }
            $archive = @('archive', '--format=tar', "--prefix=$prefix", '-o', $part)
            if (-not $repo.Path) { $archive += "--add-file=$manifestFile" }
            Invoke-Git $repo.Dir ($archive + 'HEAD') | Out-Host
            $parts += $part
        }

        $output = [IO.File]::Create($partial)
        try {
            if ($OutputPath -notmatch '\.tar$') {
                $output = New-Object IO.Compression.GZipStream($output, [IO.Compression.CompressionLevel]::Optimal)
            }
            foreach ($part in $parts) { Add-TarContent -TarFile $part -Destination $output }
            $end = New-Object byte[] 1024                       # end-of-archive marker
            $output.Write($end, 0, $end.Length)
        }
        finally { $output.Dispose() }
        Move-Item -LiteralPath $partial -Destination $OutputPath -Force

        $hash = (Get-FileHash -LiteralPath $OutputPath -Algorithm SHA256).Hash.ToLower()
        [IO.File]::WriteAllText("$OutputPath.sha256", "$hash  $(Split-Path -Leaf $OutputPath)`n")
        Write-Host "==> Done: $OutputPath ($($submodules.Count) submodules)" -ForegroundColor Green
        Get-Item -LiteralPath $OutputPath
    }
    finally {
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
        if ($KeepWorkDir) { Write-Host "Work directory kept: $workDir" }
        else { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
        $script:GitConfig = $baseConfig
    }
}

# Read an optional CSV column
function Get-Field($Row, [string]$Name) {
    $property = $Row.PSObject.Properties[$Name]
    if ($property -and $property.Value) { "$($property.Value)".Trim() } else { '' }
}

function Get-RepoName([string]$Url) {
    (($Url.TrimEnd('/', '\') -split '[/\\:]')[-1]) -replace '\.git$', ''
}

# Process every row of the list, skipping tarballs that already exist
function Export-List {
    $lines = @(Get-Content -LiteralPath $ListFile -Encoding UTF8 | Where-Object { $_ -notmatch '^\s*(#|$)' })
    $rows = @($lines | ConvertFrom-Csv)
    if (-not $rows) { throw "No entry found in '$ListFile'." }
    foreach ($column in 'Url', 'Ref') {
        if (-not $rows[0].PSObject.Properties[$column]) { throw "'$ListFile' has no '$column' column." }
    }
    $directory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
    $claimed = @{}

    foreach ($row in $rows) {
        $url = Get-Field $row 'Url'
        $tag = Get-Field $row 'Ref'
        $result = [pscustomobject]@{ Status = ''; Url = Hide-Credential $url; Ref = $tag; Output = ''; Message = '' }
        try {
            if (-not $url -or -not $tag) { throw 'Url and Ref are required.' }
            $name = Get-Field $row 'OutputName'
            $isDefaultName = -not $name
            if ($isDefaultName) { $name = "$(Get-RepoName $url)-$($tag -replace '[^\w.\-]', '_').tgz" }
            $result.Output = Join-Path $directory $name

            if ($claimed.ContainsKey($result.Output)) {
                throw 'Same output file as an earlier row; set a different OutputName.'
            }
            $claimed[$result.Output] = $true

            $candidates = @($result.Output)
            if ($isDefaultName) { $candidates += $result.Output -replace '\.tgz$', '.tar.gz' }
            $existing = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

            if ($existing -and -not $Force) {
                $result.Status = 'Skipped'
                $result.Output = $existing
                Write-Host "--- Skipped (already present): $existing" -ForegroundColor DarkGray
            }
            else {
                $exclude = @($ExcludeSubmodule) +
                    @((Get-Field $row 'ExcludeSubmodule') -split ';' | Where-Object { $_ })
                $isShallow = [bool]$Shallow -or ((Get-Field $row 'Shallow') -match '^(true|yes|1)$')
                [void](Export-Repository -RepositoryUrl $url -Ref $tag -OutputPath $result.Output `
                        -ExcludeSubmodule $exclude -Shallow $isShallow)
                $result.Status = 'Exported'
            }
        }
        catch {
            $result.Status = 'Failed'
            $result.Message = $_.Exception.Message
            Write-Warning "$($result.Url) [$tag]: $($result.Message)"
        }
        $result
    }
}

# ---------------------------------------------------------------- main
if ($Help -or ($PSCmdlet.ParameterSetName -eq 'Single' -and -not $RepositoryUrl)) {
    Get-Help $PSCommandPath -Detailed | Out-String | Write-Host
    return
}
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git was not found in PATH.' }

if ($PSCmdlet.ParameterSetName -eq 'List') {
    $results = @(Export-List)
    $results
    $failed = @($results | Where-Object { $_.Status -eq 'Failed' }).Count
    Write-Host "==> $($results.Count) entries, $failed failed"
    if ($failed) { exit 1 }
}
else {
    if (-not $Ref) { throw 'Ref is required. Run with -Help for usage.' }
    Export-Repository -RepositoryUrl $RepositoryUrl -Ref $Ref -OutputPath $OutputPath `
        -ExcludeSubmodule $ExcludeSubmodule -Shallow $Shallow
}