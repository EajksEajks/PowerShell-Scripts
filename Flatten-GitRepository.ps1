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
  Turn a repository's submodules (nested ones too) into subtrees, and keep the result up to date.

.DESCRIPTION
  Convert  Clone -RepoUrl into -Path and replace every submodule with a subtree.
  Update   Refresh a converted clone in -Path from its upstream repository.
  Batch    Convert each entry of -ListFile and write <name>.tgz into -OutputDir.
           An entry whose .tgz already exists is skipped. Delete the .tgz to rebuild it.
           A failed entry does not stop the others; the script fails at the end.

  CONFIG FILE (-ConfigFile, JSON, no -Action). Each entry whose 'path' is missing or
  empty is converted, otherwise updated. A failed entry does not stop the others;
  a summary is printed and the exit code is 1 if any failed.
    { "defaults":     { "push": true },
      "repositories": [
        { "repoUrl": "https://host/org/app.git", "path": "app",
          "pushUrl": "https://host/you/app-mono.git" },
        { "repoUrl": "https://host/org/tool.git", "path": "D:/src/tool",
          "branch": "develop", "latest": true, "push": false } ] }
  Keys: repoUrl, path, branch, pushUrl, latest, fullHistory, push.
  'branch' and 'fullHistory' only apply when an entry is converted. Relative paths
  start from the config file's folder. -Latest and -Push apply to every entry.
  With push, an update first merges the commits found on 'origin'.

  LIST FILE (.json or .csv). Only repoUrl is required.
    name         archive name without .tgz (default: repository name, plus -branch if set)
    repoUrl      source repository
    branch       branch to clone
    pushUrl      your own remote
    push         true/false, push to pushUrl (needs pushUrl)
    latest       true/false, use component branch tips
    fullHistory  true/false, import full component history
  Relative local paths in repoUrl and pushUrl start from the list file's folder.

  JSON:  [ { "repoUrl": "https://host/org/app.git", "branch": "main" },
           { "name": "tools", "repoUrl": "https://host/org/tools.git", "fullHistory": true } ]
  CSV:   name,repoUrl,branch,fullHistory
         tools,https://host/org/tools.git,main,true

.PARAMETER Action
  Convert, Update or Batch.
.PARAMETER Path
  Convert: folder to create. Update: the converted clone.
.PARAMETER RepoUrl
  Convert: source repository.
.PARAMETER Branch
  Convert: branch to clone (default: remote HEAD).
.PARAMETER PushUrl
  Convert: your own remote, registered as 'origin'.
.PARAMETER Latest
  Follow each component's branch tip instead of the commits pinned upstream.
.PARAMETER FullHistory
  Convert: import full component history (default: squash).
.PARAMETER Push
  Push to 'origin' when done.
.PARAMETER ListFile
  Batch: .json or .csv list of repositories.
.PARAMETER OutputDir
  Batch: folder that receives the .tgz files.
.PARAMETER ConfigFile
  JSON list of repositories to convert or update.
.PARAMETER Help
  Show this help.

.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -Help
.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -Action Convert -RepoUrl https://host/org/app.git -Path C:\src\app
.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -Action Update -Path C:\src\app -Latest -Push
.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -ConfigFile .\repos.config.json
.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -Action Batch -ListFile .\repos.json -OutputDir D:\archives
#>
[CmdletBinding()]
param(
    [ValidateSet('Convert', 'Update', 'Batch')][string]$Action,
    [string]$Path,
    [string]$RepoUrl,
    [string]$Branch,
    [string]$PushUrl,
    [switch]$Latest,
    [switch]$FullHistory,
    [switch]$Push,
    [string]$ListFile,
    [string]$OutputDir,
    [string]$ConfigFile,
    [Alias('h')][switch]$Help
)

if ($Help -or (-not $Action -and -not $ConfigFile)) {
    # print the block above as written; Get-Help output varies between installations
    if ((Get-Content -Raw -LiteralPath $PSCommandPath) -match '(?s)<#\r?\n(.*?)\r?\n#>') { $Matches[1] }
    return
}

# Exit codes are checked explicitly: git writes progress to stderr, which must not abort the script.
$ErrorActionPreference = 'Continue'
$ManifestName = '.gitsubtrees.json'

function Invoke-Git {
    $out = & git -c core.quotepath=false @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed (exit $LASTEXITCODE)" }
    $out
}

function Test-GitCommit([string]$Sha) {
    & git cat-file -e "$Sha^{commit}" 2>$null
    return ($LASTEXITCODE -eq 0)
}

# Same rule as git: './' and '../' submodule URLs are relative to the parent's URL.
function Resolve-SubUrl([string]$Base, [string]$Url) {
    if ($Url -notmatch '^\.\.?/') { return $Url }
    $b = $Base.TrimEnd('/', '\') -replace '\\', '/'
    $sep = '/'
    while ($Url -match '^(\.\.?)/(.*)$') {
        $dots = $Matches[1]; $Url = $Matches[2]
        if ($dots -eq '..') {
            $i = [Math]::Max($b.LastIndexOf('/'), $b.LastIndexOf(':'))
            if ($i -lt 0) { throw "Cannot resolve relative URL against '$Base'" }
            $sep = $b.Substring($i, 1)
            $b = $b.Substring(0, $i)
        } else { $sep = '/' }
    }
    return "$b$sep$Url"
}

function Get-DefaultBranch([string]$Url) {
    foreach ($line in (Invoke-Git ls-remote --symref $Url HEAD)) {
        if ($line -match '^ref:\s+refs/heads/(\S+)\s+HEAD') { return $Matches[1] }
    }
    throw "No default branch found for $Url"
}

# Walk a commit and return every submodule below it, parents before children.
function Get-SubmoduleTree {
    param([string]$Commit, [string]$BaseUrl, [string]$Prefix, [string]$Parent, [string]$SuperBranch)

    $links = @(Invoke-Git ls-tree -r --full-tree $Commit | Where-Object { $_ -match '^160000 ' })
    if ($links.Count -eq 0) { return }

    $cfg = @{}
    foreach ($line in (Invoke-Git config --blob "${Commit}:.gitmodules" --list)) {
        if ($line -match '^submodule\.(.+)\.(path|url|branch)=(.*)$') {
            if (-not $cfg.ContainsKey($Matches[1])) { $cfg[$Matches[1]] = @{} }
            $cfg[$Matches[1]][$Matches[2]] = $Matches[3]
        }
    }

    foreach ($link in $links) {
        $null = $link -match '^160000 commit ([0-9a-f]+)\t(.+)$'
        $sha = $Matches[1]; $rel = $Matches[2]
        $mod = $cfg.Values | Where-Object { $_.path -ceq $rel } | Select-Object -First 1
        if (-not $mod) { throw "Submodule '$Prefix$rel' has no entry in .gitmodules" }

        $url = Resolve-SubUrl $BaseUrl $mod.url
        $track = $mod.branch
        if ($track -eq '.') { $track = $SuperBranch }
        if (-not $track) { $track = Get-DefaultBranch $url }

        Write-Host "  fetching $Prefix$rel from $url"
        $ns = "refs/subtree-import/" + (("$Prefix$rel") -replace '[^A-Za-z0-9_-]', '_')
        Invoke-Git fetch --quiet --no-tags $url "+refs/heads/*:$ns/heads/*" "+refs/tags/*:$ns/tags/*" | Out-Null

        if ($Latest) {
            $sha = Invoke-Git rev-parse "$ns/heads/$track"
        } elseif (-not (Test-GitCommit $sha)) {
            # pinned commit is on no branch or tag any more: ask for it by id
            Invoke-Git fetch --quiet --no-tags $url $sha | Out-Null
        }

        [pscustomobject]@{ path = "$Prefix$rel"; url = $url; branch = $track; commit = "$sha"; parent = $Parent }

        Get-SubmoduleTree -Commit $sha -BaseUrl $url -Prefix "$Prefix$rel/" -Parent "$Prefix$rel" -SuperBranch $track
    }
}

function Read-Manifest {
    if (-not (Test-Path $ManifestName)) { throw "$ManifestName not found. Run -Action Convert first." }
    Get-Content -Raw -Path $ManifestName | ConvertFrom-Json
}

function Save-Manifest($Data) {
    $file = Join-Path (Get-Location).ProviderPath $ManifestName
    [IO.File]::WriteAllText($file, (($Data | ConvertTo-Json -Depth 5) + "`n"))
    Invoke-Git add -- $ManifestName | Out-Null
}

function Save-Commit([string]$Message) {
    & git diff --cached --quiet
    if ($LASTEXITCODE -ne 0) { Invoke-Git commit --quiet -m $Message | Out-Null }
}

# During a merge, upstream still sees a submodule pointer where we have real files.
# Keep our files; the component itself is updated separately afterwards.
function Restore-Subtrees([string[]]$Prefixes) {
    # shortest first, so a parent restore already contains its children
    $done = @()
    foreach ($p in ($Prefixes | Sort-Object Length)) {
        if ($done | Where-Object { $p.StartsWith("$_/") }) { continue }
        Invoke-Git rm -r -f --cached --quiet --ignore-unmatch -- $p "$p~*" | Out-Null
        Invoke-Git reset -q HEAD -- $p | Out-Null      # index entries back from HEAD
        Invoke-Git checkout -- $p | Out-Null
        Get-Item -Path "$p~*" -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force
        $done += $p
    }
}

function Complete-Merge([string]$What) {
    $unmerged = @(Invoke-Git diff --name-only --diff-filter=U)
    if ($unmerged.Count -gt 0) {
        throw "Real conflicts while merging ${What}: $($unmerged -join ', '). Fix them, 'git add', 'git commit', then run Update again."
    }
    & git rev-parse -q --verify MERGE_HEAD *> $null
    if ($LASTEXITCODE -eq 0) { Invoke-Git commit --quiet --no-edit | Out-Null }
}

function Add-Subtree($Item, [bool]$Squash) {
    # drop the submodule pointer (if any) so that the prefix is free
    Invoke-Git rm -r -f --cached --quiet --ignore-unmatch -- $Item.path | Out-Null
    Save-Commit "Remove submodule $($Item.path)"
    if (Test-Path -LiteralPath $Item.path) { Remove-Item -LiteralPath $Item.path -Recurse -Force -ErrorAction Stop }

    $a = @('subtree', 'add', "--prefix=$($Item.path)", $Item.commit)
    if ($Squash) { $a += '--squash' }
    Invoke-Git @a | Out-Null
}

function Update-Subtree($Item, [bool]$Squash, [string[]]$Children) {
    $a = @('subtree', 'merge', "--prefix=$($Item.path)", $Item.commit,
           '-m', "Update subtree $($Item.path) to $($Item.commit.Substring(0, 10))")
    if ($Squash) { $a += '--squash' }
    & git @a | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & git rev-parse -q --verify MERGE_HEAD *> $null
        if ($LASTEXITCODE -ne 0) { throw "git subtree merge failed for $($Item.path)" }
        if ($Children) { Restore-Subtrees $Children }
        Complete-Merge $Item.path
    }
}

function Remove-RootGitmodules {
    Invoke-Git rm -f --quiet --ignore-unmatch -- .gitmodules | Out-Null
    if (Test-Path .gitmodules) { Remove-Item .gitmodules -Force }
}

# Written after every step, so that a re-run after a conflict resumes where it stopped.
function Save-State($Manifest, $State) {
    $Manifest.subtrees = @($State.Values)
    Save-Manifest $Manifest
    Save-Commit 'Record subtree versions'
}

function ConvertTo-Flag($Value) {
    if ($Value -is [bool]) { return $Value }
    switch -Regex ("$Value".Trim()) {
        '^(true|1|yes)$'   { return $true }
        '^(false|0|no|)$'  { return $false }
        default            { throw "'$Value' is not true or false" }
    }
}

# Read and check the whole list before doing any work.
function Read-RepoList([string]$File) {
    if ($File -match '\.csv$') { $rows = @(Import-Csv -LiteralPath $File) }
    else {
        $json = Get-Content -Raw -LiteralPath $File | ConvertFrom-Json
        $rows = @($json | ForEach-Object { $_ })    # Windows PowerShell 5.1 returns the array as one object
    }
    $known = 'name', 'repoUrl', 'branch', 'pushUrl', 'push', 'latest', 'fullHistory'
    $seen = @{}
    foreach ($row in $rows) {
        $bad = @($row.PSObject.Properties.Name | Where-Object { $known -notcontains $_ })
        if ($bad) { throw "Unknown field(s) in ${File}: $($bad -join ', ')" }
        if (-not $row.repoUrl) { throw "An entry in $File has no repoUrl" }
        $name = $row.name
        if (-not $name) {
            $name = ($row.repoUrl.TrimEnd('/', '\') -split '[/\\:]')[-1] -replace '\.git$', ''
            if ($row.branch) { $name += "-$($row.branch -replace '[/\\]', '-')" }
        }
        if ($name -notmatch '^\w[\w.-]*$') { throw "Invalid archive name '$name'. Set 'name' in $File." }
        if ($seen.ContainsKey($name)) { throw "Two entries produce '$name.tgz'. Give them different names." }
        $seen[$name] = $true

        $options = @{ Action = 'Convert'; RepoUrl = $row.repoUrl }
        if ($row.branch)  { $options.Branch = $row.branch }
        if ($row.pushUrl) { $options.PushUrl = $row.pushUrl }
        foreach ($flag in 'push', 'latest', 'fullHistory') { $options[$flag] = ConvertTo-Flag $row.$flag }
        if ($options.push -and -not $row.pushUrl) { throw "'$name' has push but no pushUrl" }

        [pscustomobject]@{ Name = $name; Options = $options }
    }
}

function Invoke-Batch {
    if (-not $ListFile -or -not $OutputDir) { throw '-ListFile and -OutputDir are required with -Action Batch' }
    $list = (Resolve-Path -LiteralPath $ListFile -ErrorAction Stop).ProviderPath
    $items = @(Read-RepoList $list)
    $out = (New-Item -ItemType Directory -Force -Path $OutputDir -ErrorAction Stop).FullName

    # Windows' own tar understands drive letters; a GNU tar found first on PATH does not.
    $tar = 'tar'
    if ($env:SystemRoot) {
        $native = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (Test-Path $native) { $tar = $native }
    }

    $failed = @()
    foreach ($item in $items) {
        $archive = Join-Path $out "$($item.Name).tgz"
        if (Test-Path -LiteralPath $archive) { Write-Host "[skip]  $($item.Name): archive exists"; continue }

        Write-Host "[build] $($item.Name)"
        $work = Join-Path ([IO.Path]::GetTempPath()) ('st-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $partial = "$archive.partial"
        try {
            New-Item -ItemType Directory -Path $work -ErrorAction Stop | Out-Null
            $options = $item.Options
            Push-Location -LiteralPath (Split-Path -Parent $list)
            try { & $PSCommandPath @options -Path (Join-Path $work $item.Name) }
            finally { Pop-Location }

            & $tar -czf $partial -C $work $item.Name
            if ($LASTEXITCODE -ne 0) { throw "tar failed (exit $LASTEXITCODE)" }
            # renamed last, so that an interrupted run never looks finished
            Move-Item -LiteralPath $partial -Destination $archive -ErrorAction Stop
        }
        catch {
            Write-Warning "$($item.Name): $($_.Exception.Message)"
            $failed += $item.Name
        }
        finally {
            Remove-Item -LiteralPath $work, $partial -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if ($failed) { throw "Batch finished with $($failed.Count) failure(s): $($failed -join ', ')" }
    Write-Host 'Batch finished.'
}

function Invoke-ConfigBatch([string]$File, [string]$Script, [bool]$AllLatest, [bool]$AllPush) {
    if (-not (Test-Path -LiteralPath $File)) { throw "Config file '$File' not found" }
    $File = (Resolve-Path -LiteralPath $File).ProviderPath
    $base = Split-Path -Parent $File
    $config = Get-Content -Raw -LiteralPath $File | ConvertFrom-Json -ErrorAction Stop
    if (-not $config.repositories) { throw "No 'repositories' list in $File" }

    # validate everything before touching any repository
    $known = 'repoUrl', 'path', 'branch', 'pushUrl', 'latest', 'fullHistory', 'push'
    $jobs = @(foreach ($entry in $config.repositories) {
        $o = @{}
        foreach ($source in $config.defaults, $entry) {
            if ($null -eq $source) { continue }
            foreach ($prop in $source.PSObject.Properties) {
                if ($known -notcontains $prop.Name) { throw "Unknown key '$($prop.Name)' in $File" }
                if (@('latest', 'fullHistory', 'push') -contains $prop.Name -and $prop.Value -isnot [bool]) {
                    throw "'$($prop.Name)' must be true or false (without quotes) in $File"
                }
                $o[$prop.Name] = $prop.Value
            }
        }
        if (-not $o.path) { throw "An entry has no 'path' in $File" }
        if (-not [IO.Path]::IsPathRooted($o.path)) { $o.path = Join-Path $base $o.path }
        foreach ($key in 'repoUrl', 'pushUrl') {
            # local repositories may be given relative to the config file
            if ($o[$key] -and $o[$key] -match '^\.\.?[\\/]') { $o[$key] = Join-Path $base $o[$key] }
        }
        $o
    })

    $results = foreach ($job in $jobs) {
        $exists = (Test-Path -LiteralPath $job.path) -and
                  @(Get-ChildItem -LiteralPath $job.path -Force | Select-Object -First 1).Count -gt 0
        $mode = if ($exists) { 'Update' } else { 'Convert' }
        Write-Host "`n=== $mode $($job.path)"

        $p = @{ Action = $mode; Path = $job.path }
        if ($job.pushUrl) { $p.PushUrl = $job.pushUrl }
        if ($AllLatest -or $job.latest) { $p.Latest = $true }
        if ($AllPush -or $job.push) { $p.Push = $true }
        if ($mode -eq 'Convert') {
            if ($job.repoUrl) { $p.RepoUrl = $job.repoUrl }
            if ($job.branch) { $p.Branch = $job.branch }
            if ($job.fullHistory) { $p.FullHistory = $true }
        }

        $status = 'OK'; $detail = ''
        try { & $Script @p | Out-Host }
        catch { $status = 'FAILED'; $detail = "$_"; Write-Host "FAILED: $_" -ForegroundColor Red }
        [pscustomobject]@{ Status = $status; Mode = $mode; Path = $job.path; Detail = $detail }
    }

    Write-Host "`n=== Summary"
    foreach ($r in $results) {
        Write-Host ('{0,-6} {1,-7} {2} {3}' -f $r.Status, $r.Mode, $r.Path, $r.Detail)
    }
    return @($results | Where-Object { $_.Status -ne 'OK' }).Count
}

# ---------------------------------------------------------------- main
& git subtree -h *> $null
if ($LASTEXITCODE -eq 1) { throw "'git subtree' is not available. Install Git for Windows (or the git-subtree package)." }

if ($ConfigFile) {
    $clash = 'Action', 'Path', 'RepoUrl', 'Branch', 'PushUrl', 'FullHistory', 'ListFile', 'OutputDir' |
             Where-Object { $PSBoundParameters.ContainsKey($_) }
    if ($clash) { throw "-ConfigFile cannot be combined with: -$($clash -join ', -'). Put repository options in the file." }
}
if ($Action -eq 'Batch') { Invoke-Batch; return }
if (-not $ConfigFile -and -not $Path) { throw "-Path is required with -Action $Action" }

if ($ConfigFile) {
    $failed = Invoke-ConfigBatch $ConfigFile $PSCommandPath $Latest.IsPresent $Push.IsPresent
    if ($failed) { exit 1 }
    exit 0
}

$start = Get-Location
$partial = $null     # directory to delete if a conversion fails half-way
try {
    if ($Action -eq 'Convert') {
        if (-not $RepoUrl) { throw '-RepoUrl is required with -Action Convert' }
        if ((Test-Path -LiteralPath $Path) -and (Get-ChildItem -LiteralPath $Path -Force)) { throw "'$Path' exists and is not empty" }
        # a local source must become absolute, because we change directory below
        if (Test-Path -LiteralPath $RepoUrl) { $RepoUrl = (Resolve-Path -LiteralPath $RepoUrl).ProviderPath }

        $cloneArgs = @('clone', '--origin', 'upstream', '--no-recurse-submodules')
        if ($Branch) { $cloneArgs += @('--branch', $Branch) }
        $partial = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
        Invoke-Git @cloneArgs $RepoUrl $Path | Out-Null
        Set-Location -LiteralPath $Path -ErrorAction Stop
        $Branch = Invoke-Git rev-parse --abbrev-ref HEAD

        $items = @(Get-SubmoduleTree -Commit HEAD -BaseUrl $RepoUrl -Prefix '' -Parent '' -SuperBranch $Branch)
        $squash = -not $FullHistory
        foreach ($item in $items) {
            Write-Host "Converting $($item.path) @ $($item.commit.Substring(0, 10))"
            Add-Subtree $item $squash
        }
        Remove-RootGitmodules
        Save-Manifest ([pscustomobject]@{ branch = "$Branch"; sourceUrl = $RepoUrl; squash = $squash; subtrees = $items })
        Save-Commit "Convert submodules to subtrees"
        if ($PushUrl) { Invoke-Git remote add origin $PushUrl | Out-Null }
        $partial = $null
        Write-Host "Done: $($items.Count) submodule(s) converted."
    }
    else {
        Set-Location -LiteralPath $Path -ErrorAction Stop
        if (@(Invoke-Git status --porcelain).Count -gt 0) { throw 'Working tree is not clean. Commit or stash first.' }
        $Branch = (Read-Manifest).branch
        if ((Invoke-Git rev-parse --abbrev-ref HEAD) -ne $Branch) { Invoke-Git checkout --quiet $Branch | Out-Null }

        if ($PushUrl -and (@(Invoke-Git remote) -notcontains 'origin')) { Invoke-Git remote add origin $PushUrl | Out-Null }
        if ($Push) {
            # merge what others have pushed to your repository, or the final push is rejected
            Invoke-Git fetch --quiet origin | Out-Null
            & git rev-parse -q --verify "refs/remotes/origin/$Branch" *> $null
            if ($LASTEXITCODE -eq 0) { Invoke-Git merge --quiet --no-edit "origin/$Branch" | Out-Null }
        }
        $m = Read-Manifest
        $old = @($m.subtrees)

        # a fresh clone of the converted repository has no 'upstream' remote yet
        if (@(Invoke-Git remote) -notcontains 'upstream') { Invoke-Git remote add upstream $m.sourceUrl | Out-Null }

        # 1. merge the superproject's own changes
        Invoke-Git fetch --quiet --prune upstream | Out-Null
        & git merge-base --is-ancestor "upstream/$Branch" HEAD
        if ($LASTEXITCODE -ne 0) {
            & git merge --no-ff --no-commit "upstream/$Branch" | Out-Null
            & git rev-parse -q --verify MERGE_HEAD *> $null
            if ($LASTEXITCODE -ne 0) { throw "Merge of upstream/$Branch did not start" }
            if ($old.Count) { Restore-Subtrees @($old.path) }
            Remove-RootGitmodules
            Complete-Merge "upstream/$Branch"
        }

        # 2. reconcile components with what upstream declares now
        $new = @(Get-SubmoduleTree -Commit "upstream/$Branch" -BaseUrl $m.sourceUrl -Prefix '' -Parent '' -SuperBranch $Branch)

        $state = [ordered]@{}
        foreach ($o in $old) { $state[$o.path] = $o }

        foreach ($gone in ($old | Where-Object { @($new.path) -cnotcontains $_.path })) {
            Write-Host "Removing $($gone.path) (no longer a submodule upstream)"
            Invoke-Git rm -r -f --quiet --ignore-unmatch -- $gone.path | Out-Null
            # upstream may have replaced the submodule with ordinary files
            if (Invoke-Git ls-tree "upstream/$Branch" -- $gone.path) {
                Invoke-Git checkout "upstream/$Branch" -- $gone.path | Out-Null
            }
            Save-Commit "Remove subtree $($gone.path)"
            $state.Remove($gone.path)
            Save-State $m $state
        }

        foreach ($item in $new) {
            $prev = $old | Where-Object { $_.path -ceq $item.path } | Select-Object -First 1
            if (-not $prev) {
                Write-Host "Adding $($item.path)"
                Add-Subtree $item $m.squash
                $state[$item.path] = $item
                Save-State $m $state
            } elseif ($prev.commit -ne $item.commit) {
                Write-Host "Updating $($item.path): $($prev.commit.Substring(0, 10)) -> $($item.commit.Substring(0, 10))"
                $children = @($new | Where-Object { $_.path.StartsWith("$($item.path)/") -and (@($old.path) -ccontains $_.path) } | ForEach-Object { $_.path })
                Update-Subtree $item $m.squash $children
                $state[$item.path] = $item
                Save-State $m $state
            }
        }
        $m.subtrees = $new
        Save-Manifest $m
        Save-Commit 'Record subtree versions'
        Write-Host 'Up to date.'
    }

    if ($Push) { Invoke-Git push origin $Branch | Out-Null }
}
finally {
    Set-Location -LiteralPath $start.Path
    if ($partial -and (Test-Path -LiteralPath $partial)) {
        Remove-Item -LiteralPath $partial -Recurse -Force
    }
}