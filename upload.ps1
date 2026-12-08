<#
.SYNOPSIS
    把本地改动一键提交到 GitHub（走 api.github.com，绕开 github.com:443 被墙的问题）。

.DESCRIPTION
    1. 从 git remote 解析 owner/repo，从 Windows 凭据管理器或 $env:GITHUB_TOKEN 取令牌
    2. 用 API 读远端当前分支的 tree，和本地文件逐一比对 blob SHA，只上传有变化的文件
    3. 用 Git Data API 建 blob → tree → commit → 更新 ref，一个提交搞定

.EXAMPLE
    .\upload.ps1
    .\upload.ps1 -Message "修复 add 溢出"
    .\upload.ps1 -DryRun          # 只列出会改哪些文件，不提交
    .\upload.ps1 -Include calc.*  # 只传匹配的文件
    .\upload.ps1 -Prune           # 顺带删除远端有、本地已删的文件
#>
[CmdletBinding()]
param(
    [string]$Message,
    [string]$Branch,
    [string]$Include,
    [switch]$DryRun,
    [switch]$Prune
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------- 基础 ----------

function Get-RepoRoot {
    $root = (& git rev-parse --show-toplevel 2>$null)
    if (-not $root) { throw "当前目录不在 git 仓库里：$PWD" }
    return $root.Trim()
}

function Get-RemoteInfo {
    param([string]$Root)
    $url = (& git -C $Root remote get-url origin 2>$null)
    if (-not $url) { throw "没有 origin 远端，先 git remote add origin ..." }
    $url = $url.Trim()
    if ($url -match 'github\.com[:/]+([^/]+)/(.+?)(?:\.git)?/?$') {
        return [pscustomobject]@{ Owner = $matches[1]; Repo = $matches[2]; Url = $url }
    }
    throw "看不懂这个远端地址：$url"
}

function Get-Token {
    if ($env:GITHUB_TOKEN) { return $env:GITHUB_TOKEN.Trim() }
    $out = "protocol=https`nhost=github.com`n`n" | & git credential fill 2>$null
    $line = $out | Where-Object { $_ -like 'password=*' } | Select-Object -First 1
    if ($line) { return ($line -replace '^password=', '').Trim() }
    throw "拿不到 GitHub 令牌。任选一种：`n  1) git credential approve 存入凭据管理器（protocol=https host=github.com username=<你> password=<令牌>）`n  2) 设置环境变量 GITHUB_TOKEN"
}

function Invoke-GhApi {
    param(
        [string]$Path,
        [string]$Method = 'GET',
        $Body = $null,
        [hashtable]$Headers
    )
    $params = @{
        Uri         = "https://api.github.com$Path"
        Method      = $Method
        Headers     = $Headers
        TimeoutSec  = 60
        ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 10 -Compress
        $params['Body'] = [Text.Encoding]::UTF8.GetBytes($json)
        $params['ContentType'] = 'application/json; charset=utf-8'
    }
    try {
        return Invoke-RestMethod @params
    }
    catch {
        $detail = ''
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = $_.ErrorDetails.Message }
        throw "$Method $Path 失败：$($_.Exception.Message)`n$detail"
    }
}

# git blob 的 SHA-1 = sha1("blob <字节数>\0" + 内容)，和远端 tree 里的 sha 可直接比
function Get-BlobSha {
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $header = [Text.Encoding]::ASCII.GetBytes("blob $($bytes.Length)`0")
    $sha1 = [Security.Cryptography.SHA1]::Create()
    try {
        $hash = $sha1.ComputeHash([byte[]]($header + $bytes))
    }
    finally { $sha1.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

# ---------- 主流程 ----------

$root = Get-RepoRoot
Set-Location $root
$remote = Get-RemoteInfo -Root $root
$token = Get-Token
$headers = @{
    Authorization          = "token $token"
    'User-Agent'           = 'dsh-upload-script'
    Accept                 = 'application/vnd.github+json'
}

$repoPath = "/repos/$($remote.Owner)/$($remote.Repo)"
$repoInfo = Invoke-GhApi -Path $repoPath -Headers $headers
if (-not $Branch) { $Branch = $repoInfo.default_branch }

Write-Host "仓库 $($remote.Owner)/$($remote.Repo) 分支 $Branch" -ForegroundColor Cyan

$ref = $null
try {
    $ref = Invoke-GhApi -Path "$repoPath/git/ref/heads/$Branch" -Headers $headers
}
catch {
    if ($Branch -eq $repoInfo.default_branch) { throw }
    Write-Host "分支 $Branch 不存在，从 $($repoInfo.default_branch) 新建" -ForegroundColor Yellow
    $baseRef = Invoke-GhApi -Path "$repoPath/git/ref/heads/$($repoInfo.default_branch)" -Headers $headers
    Invoke-GhApi -Path "$repoPath/git/refs" -Method Post -Headers $headers -Body @{
        ref = "refs/heads/$Branch"
        sha = $baseRef.object.sha
    } | Out-Null
    $ref = Invoke-GhApi -Path "$repoPath/git/ref/heads/$Branch" -Headers $headers
}
$headSha = $ref.object.sha
$headCommit = Invoke-GhApi -Path "$repoPath/git/commits/$headSha" -Headers $headers

$remoteTree = Invoke-GhApi -Path "$repoPath/git/trees/$($headCommit.tree.sha)?recursive=1" -Headers $headers
$remoteFiles = @{}
foreach ($node in $remoteTree.tree) {
    if ($node.type -eq 'blob') { $remoteFiles[$node.path] = $node.sha }
}

# 本地应该被版本控制的文件：已跟踪 + 未忽略的新文件
$localFiles = @(& git -C $root ls-files --cached --others --exclude-standard)
$localFiles = $localFiles | Where-Object { $_ } | Sort-Object -Unique

$changed = @()
$deleted = @()
foreach ($rel in $localFiles) {
    $full = Join-Path $root $rel
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
    $sha = Get-BlobSha -Path $full
    if ($remoteFiles.ContainsKey($rel) -and $remoteFiles[$rel] -eq $sha) { continue }
    $action = if ($remoteFiles.ContainsKey($rel)) { 'M' } else { 'A' }
    $changed += [pscustomobject]@{ Path = $rel; Full = $full; Sha = $sha; Action = $action }
}

if ($Prune) {
    $localSet = @{}
    foreach ($rel in $localFiles) { $localSet[$rel] = $true }
    foreach ($rel in $remoteFiles.Keys) {
        if (-not $localSet.ContainsKey($rel)) { $deleted += $rel }
    }
}

# -Include 支持通配符，只传指定的文件；多个模式用逗号分隔，如 -Include "calc.*,upload.ps1"
$patterns = @()
if ($Include) {
    $patterns = @($Include -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
if ($patterns.Count -gt 0) {
    $matchCount = 0
    $changed = @($changed | Where-Object {
        $path = $_.Path
        $hit = @($patterns | Where-Object { $path -like $_ }).Count -gt 0
        if ($hit) { $script:matchCount++ }
        $hit
    })
    $deleted = @($deleted | Where-Object {
        $path = $_
        @($patterns | Where-Object { $path -like $_ }).Count -gt 0
    })
    if ($changed.Count -eq 0 -and $deleted.Count -eq 0) {
        Write-Host "改动里没有匹配 -Include 的文件（模式：$($patterns -join ', ')）" -ForegroundColor Yellow
    }
}

if ($changed.Count -eq 0 -and $deleted.Count -eq 0) {
    Write-Host "没有需要上传的变化。" -ForegroundColor Green
    return
}

foreach ($c in $changed) {
    $color = if ($c.Action -eq 'A') { 'Green' } else { 'Yellow' }
    Write-Host ("  {0}  {1}" -f $c.Action, $c.Path) -ForegroundColor $color
}
foreach ($d in $deleted) { Write-Host ("  D  {0}" -f $d) -ForegroundColor Red }

if ($DryRun) {
    Write-Host "`n（-DryRun：没有提交）" -ForegroundColor DarkGray
    return
}

if (-not $Message) {
    $names = @($changed | ForEach-Object { $_.Path }) + @($deleted | ForEach-Object { $_ })
    if ($names.Count -le 3) {
        $Message = "Update " + ($names -join ", ")
    } else {
        $Message = "Update $($names.Count) files"
    }
}

# 1) 上传 blob
$treeItems = New-Object System.Collections.ArrayList
foreach ($c in $changed) {
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($c.Full))
    $blob = Invoke-GhApi -Path "$repoPath/git/blobs" -Method Post -Headers $headers -Body @{
        content  = $b64
        encoding = 'base64'
    }
    [void]$treeItems.Add(@{ path = $c.Path; mode = '100644'; type = 'blob'; sha = $blob.sha })
}
foreach ($d in $deleted) {
    [void]$treeItems.Add(@{ path = $d; mode = '100644'; type = 'blob'; sha = $null })
}

# 2) 建 tree
$tree = Invoke-GhApi -Path "$repoPath/git/trees" -Method Post -Headers $headers -Body @{
    base_tree = $headCommit.tree.sha
    tree      = @($treeItems)
}

# 3) 建 commit
$newCommit = Invoke-GhApi -Path "$repoPath/git/commits" -Method Post -Headers $headers -Body @{
    message = $Message
    tree    = $tree.sha
    parents = @($headSha)
}

# 4) 移动分支
Invoke-GhApi -Path "$repoPath/git/refs/heads/$Branch" -Method Patch -Headers $headers -Body @{
    sha   = $newCommit.sha
    force = $false
} | Out-Null

Write-Host "`n已提交：$Message" -ForegroundColor Green
Write-Host "提交:  https://github.com/$($remote.Owner)/$($remote.Repo)/commit/$($newCommit.sha)"
Write-Host "对比:  https://github.com/$($remote.Owner)/$($remote.Repo)/compare/$headSha...$($newCommit.sha)"
if ($Branch -ne $repoInfo.default_branch) {
    Write-Host "开 PR: https://github.com/$($remote.Owner)/$($remote.Repo)/compare/$($repoInfo.default_branch)...${Branch}?expand=1" -ForegroundColor Cyan
}
Write-Host "`n注意：本地分支指针没有动（github.com 直连不通，没法 fetch）。" -ForegroundColor DarkGray
Write-Host "下次能连上时执行 git pull 即可同步，内容已经一致。" -ForegroundColor DarkGray
