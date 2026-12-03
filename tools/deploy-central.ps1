#Requires -Version 5.1
<#
.SYNOPSIS
    lizl-java-data-analyzer 一键发布到 Maven 中央仓库：前置校验 -> 隔离构建 -> 签名上传 -> 汇总。

.DESCRIPTION
    严格模式：任一步骤失败立即中止，输出失败步骤、执行命令、退出码、原始输出、
    已完成步骤，以及是否有远端变更、如何回滚。

    与 tools/release.ps1 的分工：
      - release.ps1：打 GitHub / Gitee Release、上传 jar 附件；**不发 Maven Central**
      - 本脚本：把标签版本签名后上传到 Central Portal；**不动 git 远端**

    与 release.ps1 一致的既有范式：
      - 版本号唯一来源：本地标签 vX.Y.Z 指向提交里的 pom <version>（支持发布历史版本）
      - 指定 -Tag 时用该标签，否则取最高的 vX.Y.Z 标签（按版本号比大小，不按字符串）
      - 标签必须是轻量标签（直接指向提交）；标签版本与 pom 版本必须一致
      - 构建：git worktree 独立检出标签提交，主工作区不受影响
      - 前置校验：Central 上不能已存在同版本、GPG 私钥可用、
        ~/.m2/settings.xml 有 central 凭据（可选 gpg.passphrase）

    上传后不会自动上线：pom 里 central-publishing-maven-plugin 配的是
    autoPublish=false / waitUntil=validated，需要到 Central Portal 点 Publish。

    退出码：0 = 已成功上传（或 DryRun 结束）；2 = 用户在确认步骤取消；
            1 = 失败（含无法读取交互输入）。

    失败时**保留**隔离 worktree（含 target/）便于排查，报告末尾给出清理命令；
    同一版本重跑时会先自动清理，换版本重跑则需手工删除。

.PARAMETER Tag
    要发布的标签，如 v2.5.1。省略时取本地最高的 vX.Y.Z 标签。

.PARAMETER DryRun
    只执行到「上传前确认」为止：完成工具链、标签、Central 重复版本、GPG 与凭据校验，
    创建并清理隔离 worktree，但不执行 mvn deploy。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\deploy-central.ps1 -DryRun

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\deploy-central.ps1 -Tag v2.5.1
#>
[CmdletBinding()]
param(
    [string]$Tag,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [Text.Encoding]::UTF8

# ---------------------------------------------------------------- 常量与状态

$RepoRoot      = Split-Path -Parent $PSScriptRoot
$Branch        = 'main'
$CentralRepo   = 'https://repo1.maven.org/maven2'
$PortalUrl     = 'https://central.sonatype.com/publishing/deployments'
$SettingsPath  = Join-Path $env:USERPROFILE '.m2\settings.xml'

$AbortMarker   = 'USER_ABORTED_AT_CONFIRM'
$NoInputMarker = 'NO_INPUT_AT_CONFIRM'

$JdkCandidates = @(
    $env:LIZL_RELEASE_JAVA_HOME,
    $(if ($env:JAVA_HOME -match '1\.8') { $env:JAVA_HOME } else { '' })
)
$MavenCandidates = @(
    $env:LIZL_RELEASE_MAVEN,
    'mvn'
)

$TotalSteps = 11
$script:StepIndex    = 0
$script:CurrentStep  = ''
$script:Completed    = New-Object System.Collections.ArrayList
$script:LastCommand  = ''
$script:LastOutput   = ''
$script:LastExit     = 0
$script:Uploaded     = $false

Set-Location -LiteralPath $RepoRoot

# ---------------------------------------------------------------- 输出与断言

function Write-Head {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=' * 72) -ForegroundColor DarkGray
    Write-Host (' ' + $Text) -ForegroundColor White
    Write-Host ('=' * 72) -ForegroundColor DarkGray
}

function Step {
    param([string]$Description)
    $script:StepIndex++
    $script:CurrentStep = $Description
    Write-Host ''
    Write-Host ('[{0}/{1}] {2}' -f $script:StepIndex, $TotalSteps, $Description) -ForegroundColor Cyan
}

function Complete-Step {
    param([string]$Detail = '')
    $null = $script:Completed.Add([pscustomobject]@{
        Index  = $script:StepIndex
        Text   = $script:CurrentStep
        Detail = $Detail
    })
    if ([string]::IsNullOrWhiteSpace($Detail)) {
        Write-Host '       OK' -ForegroundColor DarkGreen
    }
    else {
        Write-Host ('       OK  {0}' -f $Detail) -ForegroundColor DarkGreen
    }
}

function Skip-Step {
    param([string]$Why)
    $null = $script:Completed.Add([pscustomobject]@{
        Index  = $script:StepIndex
        Text   = $script:CurrentStep
        Detail = '已跳过：' + $Why
    })
    Write-Host ('       跳过：{0}' -f $Why) -ForegroundColor Yellow
}

function Assert-True {
    param([bool]$Condition, [string]$Message, [string]$Evidence = '')
    if ($Condition) { return }
    $script:LastCommand = ''
    $script:LastOutput  = $Evidence
    $script:LastExit    = -1
    throw $Message
}

# ---------------------------------------------------------------- 命令执行

function Invoke-Native {
    param([string]$FilePath, [string[]]$ArgumentList, [string]$Label)

    $display = $FilePath + ' ' + ($ArgumentList -join ' ')
    $script:LastCommand = $display
    Write-Host ('       > {0}' -f $display) -ForegroundColor DarkGray

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & $FilePath @ArgumentList 2>&1 | ForEach-Object { [string]$_ }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }

    $script:LastOutput = (($raw | Out-String).Trim())
    $script:LastExit   = $code
    if ($code -ne 0) {
        throw ('{0} 失败（退出码 {1}）' -f $Label, $code)
    }
    return $script:LastOutput
}

function Find-Tool {
    param(
        [string[]]$Candidates,
        [string[]]$ProbeArgs = @(),
        [string]$Description
    )

    $tried = New-Object System.Collections.ArrayList
    foreach ($candidate in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if ($candidate -notmatch '[\\/]') {
            $resolved = Get-Command $candidate -ErrorAction SilentlyContinue
            if ($null -ne $resolved) { return $resolved.Source }
            $null = $tried.Add($candidate)
            continue
        }
        if (-not (Test-Path -LiteralPath $candidate)) {
            $null = $tried.Add($candidate + '（不存在）')
            continue
        }
        if ($ProbeArgs.Count -gt 0) {
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $null = & $candidate @ProbeArgs 2>$null
                if ($LASTEXITCODE -ne 0) {
                    $null = $tried.Add($candidate + '（探测命令失败）')
                    continue
                }
            }
            catch {
                $null = $tried.Add($candidate + '（无法执行）')
                continue
            }
            finally { $ErrorActionPreference = $previous }
        }
        return $candidate
    }

    throw ('未找到 {0}；已尝试：{1}' -f $Description, ($tried -join ' / '))
}

<#
    尽力删除临时 worktree：git 拒绝时（目录存在但不在 worktree 列表、被占用等）
    退化为直接删目录 + prune，并把结果作为布尔返回，由调用方决定是中止还是仅提示。
#>
function Remove-TempWorktree {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $true }

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & git worktree remove --force $Path *> $null
        # 目录被手工删过时 remove 无效，但 .git/worktrees 里的注册还在，必须 prune 掉，
        # 否则同版本重跑会在 worktree add 阶段失败（早退分支因此不再跳过 prune）
        $null = & git worktree prune 2>&1
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return (-not (Test-Path -LiteralPath $Path))
}

# ---------------------------------------------------------------- 辅助

<#
    只取 project 顶层节点：先剔除 parent / dependencies / build / profiles，
    避免将来引入 <parent> 或依赖里的同名节点被误匹配。
#>
function Get-PomNodeValue {
    param([string]$PomText, [string]$Node)

    $scoped = $PomText
    foreach ($block in @('parent', 'dependencies', 'build', 'profiles')) {
        $scoped = [regex]::Replace($scoped, '(?s)<' + $block + '>.*?</' + $block + '>', '')
    }
    $m = [regex]::Match($scoped, '(?s)<project[^>]*>.*?<' + $Node + '>\s*([^<]+?)\s*</' + $Node + '>')
    if (-not $m.Success) { return '' }
    return $m.Groups[1].Value
}

function Test-CentralVersionExists {
    param([string]$GroupPath, [string]$ArtifactId, [string]$Version)

    $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
    if ($null -eq $curl) {
        return [pscustomobject]@{ Reachable = $false; Exists = $false; Detail = '未找到 curl.exe，跳过 Central 重复版本检查' }
    }

    $url = ('{0}/{1}/{2}/maven-metadata.xml' -f $CentralRepo, $GroupPath, $ArtifactId)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # 状态码用换行与响应体分开，再取末行解析：直接取末尾 N 个字符会被 Out-String 的换行干扰
        $raw = & $curl.Source @('-sS', '--ssl-no-revoke', '--max-time', '30', '-w', "`n%{http_code}", $url) 2>&1 |
            ForEach-Object { [string]$_ }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }

    if ($code -ne 0) {
        return [pscustomobject]@{ Reachable = $false; Exists = $false; Detail = 'Central 元数据不可达（离线或网络异常）' }
    }

    $text = (($raw | Out-String).TrimEnd())
    $lines = @($text -split "`r?`n")
    $status = 0
    $parsed = $false
    # 倒序找第一行纯三位数字：curl 的 stderr 也被 2>&1 并进来了，最后一行不一定是状态码
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i].Trim()
        if ($line -match '^\d{3}$') {
            $status = [int]$line
            $parsed = $true
            break
        }
    }
    if (-not $parsed) {
        return [pscustomobject]@{ Reachable = $false; Exists = $false; Detail = '无法解析 Central 返回的 HTTP 状态码' }
    }
    if ($status -eq 404) {
        return [pscustomobject]@{ Reachable = $true; Exists = $false; Detail = '尚无 maven-metadata.xml（首次发布）' }
    }
    if ($status -lt 200 -or $status -ge 300) {
        return [pscustomobject]@{ Reachable = $false; Exists = $false; Detail = ('Central 元数据请求返回 HTTP {0}' -f $status) }
    }
    $exists = $text -match ('<version>\s*' + [regex]::Escape($Version) + '\s*</version>')
    return [pscustomobject]@{
        Reachable = $true
        Exists    = $exists
        Detail    = $(if ($exists) { 'Central 已存在该版本' } else { 'Central 无该版本' })
    }
}

# ---------------------------------------------------------------- 主流程

$worktreeDir  = ''
$javaHome     = ''
$version      = ''
$deploymentId = ''

Write-Head ('Maven Central 发布' + $(if ($DryRun) { '（DryRun）' } else { '' }))

try {
    # ---- 阶段 0：前置校验 -------------------------------------------------

    Step '定位工具链（JDK8 / Maven）'
    foreach ($candidate in $JdkCandidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath (Join-Path $candidate 'bin\java.exe'))) {
            $javaHome = $candidate
            break
        }
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace($javaHome)) '未找到 JDK8：请设置环境变量 LIZL_RELEASE_JAVA_HOME，或让 JAVA_HOME 指向 1.8'
    $mvn = Find-Tool -Candidates $MavenCandidates -ProbeArgs @('-v') -Description 'Maven (mvn.cmd)'
    # 只校验 bin\java.exe 存在会把 JDK 17/21 也当成 JDK8；与发版链不一致时给出可见提示（不阻断）
    $javaVersion = ''
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $javaVersion = ((& (Join-Path $javaHome 'bin\java.exe') -version 2>&1 | ForEach-Object { [string]$_ }) | Out-String).Trim()
    }
    finally {
        $ErrorActionPreference = $previous
    }
    if ($javaVersion -notmatch 'version "1\.8') {
        $firstLine = ($javaVersion -split "`r?`n" | Select-Object -First 1)
        Write-Host ('       警告：该 JAVA_HOME 不是 JDK8（{0}），产物可能与 tools/release.ps1 的发版链不一致' -f $firstLine) -ForegroundColor Yellow
    }
    Complete-Step ('JAVA_HOME={0} · mvn={1}' -f $javaHome, $mvn)

    Step '解析版本标签与发布版本'
    if ([string]::IsNullOrWhiteSpace($Tag)) {
        $tagList = Invoke-Native 'git' @('tag', '-l', 'v*') '列出本地版本标签'
        # 按版本号比大小：字符串排序会把 v2.10.0 排在 v2.9.0 之前，静默发错版本
        $candidates = @($tagList -split "`r?`n" |
            Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } |
            Sort-Object -Property @{ Expression = { [version]($_ -replace '^v', '') } })
        Assert-True ($candidates.Count -ge 1) '本地不存在任何 vX.Y.Z 版本标签，请先手工创建（git tag vX.Y.Z [<提交>]）'
        $Tag = $candidates[$candidates.Count - 1]
        if ($candidates.Count -gt 1) {
            Write-Host ('       发现 {0} 个版本标签，取最高 {1}（发布旧版请显式 -Tag）' -f $candidates.Count, $Tag) -ForegroundColor Yellow
        }
    }
    Assert-True ($Tag -match '^v\d+\.\d+\.\d+$') ('标签格式非法：{0}（期望 vX.Y.Z）' -f $Tag)

    $tagRef = 'refs/tags/' + $Tag
    # 先判存在性：标签不存在时 cat-file 只会报“退出码 128”，信息量不足
    $tagExists = $false
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $null = & git rev-parse --verify --quiet $tagRef 2>&1
        $tagExists = ($LASTEXITCODE -eq 0)
    }
    finally {
        $ErrorActionPreference = $previous
    }
    Assert-True $tagExists ('本地不存在标签 {0}；请先 git tag {0} [<提交>]' -f $Tag)

    # 本仓库约定轻量标签；annotated 标签同样能解析出提交，必须单独拒绝
    $tagType = (Invoke-Native 'git' @('cat-file', '-t', $tagRef) ('检查标签 {0} 的类型' -f $Tag)).Trim()
    Assert-True ($tagType -eq 'commit') ('标签 {0} 类型为 {1}，本仓库约定轻量标签（直接指向提交）' -f $Tag, $tagType)

    $targetSha = (Invoke-Native 'git' @('rev-parse', ($tagRef + '^{commit}')) ('解析标签 {0} 指向的提交' -f $Tag)).Trim()
    Assert-True ($targetSha -match '^[0-9a-f]{40}$') ('标签 {0} 无法解析为提交' -f $Tag) $targetSha
    $targetShort = $targetSha.Substring(0, 7)

    $targetPom = Invoke-Native 'git' @('show', ('{0}:pom.xml' -f $targetSha)) ('读取提交 {0} 的 pom.xml' -f $targetShort)
    $version    = Get-PomNodeValue $targetPom 'version'
    $groupId    = Get-PomNodeValue $targetPom 'groupId'
    $artifactId = Get-PomNodeValue $targetPom 'artifactId'
    Assert-True ($version -match '^\d+\.\d+\.\d+$') ('提交 {0} 的 pom 版本非法：{1}' -f $targetShort, $version) `
        ('解析到的 version 片段：' + $(if ($version) { $version } else { '（空）' }))
    Assert-True ($Tag -eq ('v' + $version)) ('标签 {0} 与其指向提交的 pom 版本 {1} 不一致' -f $Tag, $version)
    Assert-True (-not [string]::IsNullOrWhiteSpace($groupId) -and -not [string]::IsNullOrWhiteSpace($artifactId)) `
        ('提交 {0} 的 pom 缺少 groupId/artifactId' -f $targetShort)
    Complete-Step ('{0}:{1}:{2} · {3} → {4}' -f $groupId, $artifactId, $version, $Tag, $targetShort)

    Step '检查工作区与分支'
    # 只看已跟踪文件的改动：构建在标签提交的独立 worktree 里进行，未跟踪文件影响不到产物
    $status = Invoke-Native 'git' @('status', '--porcelain', '--untracked-files=no') '检查工作区'
    Assert-True ([string]::IsNullOrWhiteSpace($status)) '工作区存在未提交的改动，请先提交或还原' $status
    $current = (Invoke-Native 'git' @('rev-parse', '--abbrev-ref', 'HEAD') '读取当前分支').Trim()
    Assert-True ($current -eq $Branch) ('当前分支为 {0}，期望 {1}' -f $current, $Branch) $current
    Complete-Step ('{0} · 无未提交改动' -f $current)

    Step '检查 Central 是否已存在该版本'
    $groupPath = $groupId.Replace('.', '/')
    $central = Test-CentralVersionExists -GroupPath $groupPath -ArtifactId $artifactId -Version $version
    Assert-True (-not $central.Exists) `
        ('Central 已存在 {0}:{1}:{2}，同一版本不可重复发布；请升版本后重试' -f $groupId, $artifactId, $version) `
        $central.Detail
    if ($central.Reachable) {
        Complete-Step $central.Detail
    }
    else {
        Write-Host ('       警告：{0} —— 重复版本护栏本次失效，若该版本已发布，Maven 会在上传阶段报错' -f $central.Detail) -ForegroundColor Yellow
        Skip-Step $central.Detail
    }

    Step '检查 GPG 私钥'
    $gpg = Find-Tool -Candidates @('gpg') -ProbeArgs @('--version') -Description 'GnuPG (gpg)'
    $gpgOut = ''
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # 无密钥时 gpg 以非 0 退出，不能交给 Invoke-Native 抛通用错误
        $gpgOut = ((& $gpg --list-secret-keys 2>&1 | ForEach-Object { [string]$_ }) | Out-String).Trim()
    }
    finally {
        $ErrorActionPreference = $previous
    }
    # ^sec\s 排除 sec# （密钥文件存在但不可用）
    $keyMatch = [regex]::Match($gpgOut, '(?m)^sec\s+(.+)$')
    $keyEvidence = (($gpgOut -split "`r?`n" | Where-Object { $_ -match '^(sec|uid)' } | Select-Object -First 6) -join "`n")
    Assert-True ($keyMatch.Success) `
        '没有可用的 GPG 私钥（或仅存在不可用的 sec#）；Maven 的 gpg:sign 会失败' $keyEvidence
    Complete-Step ('私钥 ' + $keyMatch.Groups[1].Value.Trim())

    Step '检查 ~/.m2/settings.xml 的 central 凭据与 GPG 口令'
    Assert-True (Test-Path -LiteralPath $SettingsPath) ('找不到 {0}' -f $SettingsPath)
    $settingsText = [IO.File]::ReadAllText($SettingsPath)
    # 先按 <server> 切块再找 central：直接正则跨块会把别的 server 的 username/password 算进来
    $centralBlock = ''
    foreach ($block in [regex]::Matches($settingsText, '(?s)<server>.*?</server>')) {
        if ($block.Value -match '<id>\s*central\s*</id>') { $centralBlock = $block.Value; break }
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace($centralBlock)) `
        'settings.xml 缺少 <server><id>central</id>...</server>，central-publishing 无法认证'
    Assert-True ($centralBlock -match '<username>' -and $centralBlock -match '<password>') `
        'settings.xml 的 central server 缺少 username/password（Central Portal 的 token 用户名与口令）'
    if ($settingsText -match 'gpg\.passphrase') {
        Complete-Step 'central 凭据齐全 · gpg.passphrase 已配置（不打印内容）'
    }
    else {
        Complete-Step 'central 凭据齐全 · 未配置 gpg.passphrase（依赖 gpg-agent 或 MAVEN_GPG_PASSPHRASE）'
    }

    Step 'git worktree 独立检出发布提交'
    $worktreeDir = Join-Path ([IO.Path]::GetTempPath()) ('lizl-central-worktree-' + $version)
    Assert-True (Remove-TempWorktree $worktreeDir) ('无法清理上次残留的 worktree：{0}，请手工删除后重试' -f $worktreeDir)
    $null = Invoke-Native 'git' @('worktree', 'add', '--detach', $worktreeDir, $targetSha) '检出发布提交'
    Complete-Step $worktreeDir

    Step '确认上传（不可撤销）'
    $deployArgs = @('-B', 'clean', 'deploy', '-P', 'deploy-central', '-Dgpg.skip=false', '-f', (Join-Path $worktreeDir 'pom.xml'))
    if ($DryRun) {
        Write-Host ('       将执行：{0} {1}' -f $mvn, ($deployArgs -join ' ')) -ForegroundColor Yellow
        Skip-Step 'DryRun 不执行 deploy，也不产生任何远端写操作'
    }
    else {
        Write-Host ''
        Write-Host ('   即将签名并上传 {0}:{1}:{2} 到 Maven 中央仓库（Deployment 建立后版本号即被占用）。' -f $groupId, $artifactId, $version) -ForegroundColor Yellow
        Write-Host ('   上传完成后仍需到 {0} 点 Publish 才会公开。' -f $PortalUrl) -ForegroundColor Yellow
        Write-Host ''
        $answer = ''
        try {
            $answer = Read-Host '   输入 y 确认上传，其他任意输入中止'
        }
        catch {
            throw $NoInputMarker
        }
        # 空回车（交互式主动放弃）与非交互（CI、stdin 已关闭）都会读到空串，按 stdin 是否被重定向区分
        if ([string]::IsNullOrWhiteSpace($answer)) {
            $stdinRedirected = $true
            try { $stdinRedirected = [Console]::IsInputRedirected } catch { $stdinRedirected = $true }
            if ($stdinRedirected) { throw $NoInputMarker }
            throw $AbortMarker
        }
        if ($answer -ne 'y') { throw $AbortMarker }
        Complete-Step '已确认'
    }

    # ---- 阶段 1：签名与上传 -----------------------------------------------

    Step 'mvn clean deploy（deploy-central profile：签名 + 上传 Portal）'
    $validated = $false
    $testSummary = 'Tests: N/A'
    if ($DryRun) {
        Skip-Step 'DryRun 不执行 mvn deploy'
    }
    else {
        $env:JAVA_HOME = $javaHome
        try {
            $deployOut = Invoke-Native $mvn $deployArgs '签名并上传到 Central Portal'
        }
        catch {
            # 构建/签名阶段失败时并没有远端变更；只有输出里出现上传痕迹才按"可能已建立 deployment"处理
            if ($script:LastOutput -match '(?i)uploaded bundle|deployment\s*id\s*:') {
                $script:Uploaded = $true
                $idInError = [regex]::Match($script:LastOutput, '(?i)deployment\s*id\s*:\s*([0-9a-f-]{36})')
                if ($idInError.Success) { $deploymentId = $idInError.Groups[1].Value }
            }
            throw
        }
        # surefire 每类各打一行，总计在最后
        $testMatches = [regex]::Matches($deployOut, 'Tests run: \d+, Failures: \d+, Errors: \d+(?:, Skipped: \d+)?')
        if ($testMatches.Count -gt 0) { $testSummary = $testMatches[$testMatches.Count - 1].Value }
        $idMatch = [regex]::Match($deployOut, '(?i)deployment\s*id\s*:\s*([0-9a-f-]{36})')
        if ($idMatch.Success) { $deploymentId = $idMatch.Groups[1].Value }
        $validated = $deployOut -match '(?i)has been validated'
        # 判据不能只看 mvn 退出码：deploy 被跳过或 profile 未生效时也会 exit 0
        $script:Uploaded = ($deploymentId -ne '') -or $validated -or ($deployOut -match '(?i)uploaded bundle')
        if (-not [bool]$script:Uploaded) {
            # 不用 Assert-True：它会清空 LastCommand/LastExit，而这里的 mvn 命令与退出码 0 正是最需要的现场
            $script:LastOutput = ('deploy 输出末行：' + (@($deployOut -split "`r?`n")[-1]))
            throw 'mvn 正常结束但没有上传痕迹（未出现 deploymentId / validated / Uploaded bundle）。请先到 Central Portal 核对同名 deployment，再决定是否重跑'
        }
        Complete-Step ('{0} · {1}' -f $testSummary, $(if ($validated) { 'VALIDATED' } else { '状态未确认' }))
    }

    # ---- 阶段 2：汇总 ------------------------------------------------------

    Step '清理 worktree'
    # 尽力而为：上传已发生时，清理失败不能把整体判成发布失败
    if (Remove-TempWorktree $worktreeDir) {
        Complete-Step '已清理'
    }
    else {
        Complete-Step ('清理失败，残留：{0}' -f $worktreeDir)
        Write-Host ('       可手工执行：git worktree remove --force "{0}" ; git worktree prune' -f $worktreeDir) -ForegroundColor Yellow
    }

    Step '汇总'
    if ($DryRun) {
        Complete-Step 'DryRun 结束：未签名、未上传'
    }
    else {
        Write-Host ''
        Write-Host ('   Deployment ID : {0}' -f $(if ($deploymentId) { $deploymentId } else { '未从输出解析到，请在 Portal 查看' }))
        Write-Host ('   Portal        : {0}' -f $PortalUrl)
        if ($validated) {
            Write-Host '   下一步         : 在 Portal 点 Publish 后才会公开（autoPublish=false）'
            Complete-Step '上传完成，等待手动 Publish'
        }
        else {
            Write-Host '   注意           : 未在输出中确认 VALIDATED，请到 Portal 核对 deployment 状态' -ForegroundColor Yellow
            Complete-Step '上传可能已发生，状态待人工核对'
        }
    }
}
catch {
    if ($_.Exception.Message -eq $AbortMarker) {
        # 与 release.bat 的退出码约定对齐：2 = 用户主动取消，未产生任何远端变更
        $null = Remove-TempWorktree $worktreeDir
        Write-Host ''
        Write-Host ' [取消] 已在确认步骤中止，未产生任何远端变更。' -ForegroundColor Yellow
        exit 2
    }

    if ($_.Exception.Message -eq $NoInputMarker) {
        $null = Remove-TempWorktree $worktreeDir
        Write-Host ''
        Write-Host ' [中止] 未收到明确的 y 确认（输入为空或无法读取），未上传任何内容。' -ForegroundColor Yellow
        Write-Host '        请在终端里直接运行，或双击 deploy-central.bat（需要人工输入 y 确认）。' -ForegroundColor Yellow
        exit 1
    }

    Write-Host ''
    Write-Host ('=' * 72) -ForegroundColor Red
    Write-Host ' 发布失败' -ForegroundColor Red
    Write-Host ('=' * 72) -ForegroundColor Red
    Write-Host (' 失败步骤 : [{0}/{1}] {2}' -f $script:StepIndex, $TotalSteps, $script:CurrentStep)
    if (-not [string]::IsNullOrWhiteSpace($script:LastCommand)) {
        Write-Host (' 执行命令 : {0}' -f $script:LastCommand)
    }
    # 只隐藏断言哨兵 -1；负数（如 Windows 崩溃码）是有意义的退出码，照常打印
    if ($script:LastExit -ne 0 -and $script:LastExit -ne -1) {
        Write-Host (' 退出码   : {0}' -f $script:LastExit)
    }
    if (-not [string]::IsNullOrWhiteSpace($script:LastOutput)) {
        Write-Host ' 原始输出 :'
        $tailLines = $script:LastOutput -split "`r?`n" | Select-Object -Last 40 | ForEach-Object { '   ' + $_ }
        Write-Host (($tailLines | Out-String).TrimEnd())
    }
    if ($script:Completed.Count -gt 0) {
        Write-Host ' 已完成   :'
        foreach ($item in $script:Completed) {
            Write-Host ('   [{0}] {1} {2}' -f $item.Index, $item.Text, $item.Detail)
        }
    }
    Write-Host ''
    if ($script:Uploaded) {
        Write-Host ' 远端状态 : 可能已在 Central Portal 建立 deployment（未 Publish 前可删除）' -ForegroundColor Yellow
        Write-Host (' 回滚     : 到 {0} 找到本次 deployment 点 Drop；已 Publish 的版本无法删除' -f $PortalUrl) -ForegroundColor Yellow
    }
    else {
        # 只有真正走到 mvn deploy（第 9 步）且不是 DryRun 时，“没检测到上传痕迹”才有意义
        $remoteNote = if (-not $DryRun -and $script:StepIndex -ge 9) {
            '已进入上传步骤但未检测到上传痕迹（若插件改过日志文案，请到 Portal 核对）'
        }
        else {
            '未产生任何远端变更'
        }
        Write-Host (' 远端状态 : {0}' -f $remoteNote) -ForegroundColor DarkGray
    }
    if (-not [string]::IsNullOrWhiteSpace($worktreeDir) -and (Test-Path -LiteralPath $worktreeDir)) {
        Write-Host (' 残留     : worktree 未清理，可执行 git worktree remove --force "{0}" 后 git worktree prune' -f $worktreeDir) -ForegroundColor Yellow
    }
    Write-Host (' 错误     : {0}' -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}

exit 0
