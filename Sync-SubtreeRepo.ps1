<#
.SYNOPSIS
  Clone a repository, turn all its submodules (nested ones too) into subtrees,
  and keep that converted clone up to date.

.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -Action Convert -RepoUrl https://host/org/app.git -Path C:\src\app
.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -Action Update -Path C:\src\app
.EXAMPLE
  .\Sync-SubtreeRepo.ps1 -Action Update -Path C:\src\app -Latest -Push
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Convert', 'Update')][string]$Action,
    [Parameter(Mandatory)][string]$Path,
    [string]$RepoUrl,          # Convert: source repository
    [string]$Branch,           # Convert: branch to clone (default: remote HEAD)
    [string]$PushUrl,          # Convert: your own remote, registered as 'origin'
    [switch]$Latest,           # Update: follow each component's branch tip, not the upstream pins
    [switch]$FullHistory,      # Convert: import full component history (default: squash)
    [switch]$Push              # push to 'origin' when done
)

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

# ---------------------------------------------------------------- main
& git subtree -h *> $null
if ($LASTEXITCODE -eq 1) { throw "'git subtree' is not available. Install Git for Windows (or the git-subtree package)." }

$start = Get-Location
try {
    if ($Action -eq 'Convert') {
        if (-not $RepoUrl) { throw '-RepoUrl is required with -Action Convert' }
        if (Test-Path -LiteralPath $Path) { throw "'$Path' already exists" }
        # a local source must become absolute, because we change directory below
        if (Test-Path -LiteralPath $RepoUrl) { $RepoUrl = (Resolve-Path -LiteralPath $RepoUrl).ProviderPath }

        $cloneArgs = @('clone', '--origin', 'upstream', '--no-recurse-submodules')
        if ($Branch) { $cloneArgs += @('--branch', $Branch) }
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
        Write-Host "Done: $($items.Count) submodule(s) converted."
    }
    else {
        Set-Location -LiteralPath $Path -ErrorAction Stop
        if (@(Invoke-Git status --porcelain).Count -gt 0) { throw 'Working tree is not clean. Commit or stash first.' }
        $m = Read-Manifest
        $old = @($m.subtrees)
        $Branch = $m.branch
        if ((Invoke-Git rev-parse --abbrev-ref HEAD) -ne $Branch) { Invoke-Git checkout --quiet $Branch | Out-Null }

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
}