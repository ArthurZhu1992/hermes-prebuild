<#
.SYNOPSIS
  Hermes Windows 预编译产物同步器 —— 探测本机安装、挑要升级的版本、把 CI 编好的产物覆盖进去。

.DESCRIPTION
  配合 hermes-prebuild 仓库的 prebuild.yml 使用。它做四件事：
    1) 探测：HERMES_HOME、安装目录、版本、渠道、有没有桌面壳、Node 版本、磁盘余量
    2) 选版本：按渠道取目标 SHA（stable=最新 tag，main=上游 HEAD），或 -Ref 直接指定
    3) 下载校验：拉对应 artifact，校验 manifest / 烘焙 stamp / receipt 的 commit+platform+arch+node
    4) 覆盖并升级：备份旧产物 → 覆盖 → 运行 hermes update（--SkipUpdate 可跳过）

  校验不过就什么都不改；覆盖失败可从备份回滚。它永远不碰 HERMES_HOME 里的数据
  （sessions/skills/config），只动 hermes-agent 下被 gitignore 的编译产物。

.EXAMPLE
  .\hermes-update.ps1                    # 交互菜单
  .\hermes-update.ps1 -Diagnose          # 只看状态，不改任何东西
  .\hermes-update.ps1 -Ref v0.23.1 -Yes  # 非交互：直接干到 v0.23.1
  .\hermes-update.ps1 -CheckOnly         # 只报有没有产物/差多少，不下载（菜单里的 1）
  .\hermes-update.ps1 -Flavor cli        # 强制按纯 CLI 版处理（默认 auto：看有没有 win-unpacked）
  .\hermes-update.ps1 -DryRun            # 下载并走完全部校验，不落地
  .\hermes-update.ps1 -Rollback          # 回到上一次覆盖前的备份
#>
[CmdletBinding()]
param(
  [string]$Ref,
  [switch]$Diagnose,
  [switch]$DryRun,
  [switch]$CheckOnly,                    # 只报告「有没有产物 / 差多少」，不下载、不落地
  [switch]$Yes,
  [switch]$SkipUpdate,
  [switch]$Rollback,
  [switch]$KillDesktop,                  # 桌面在跑时直接结束它（非交互/自动化用）
  [switch]$SkipSource,                   # 跳过源码快照，交给 hermes update 自己 git fetch（需要能连 GitHub）
  [int]$KeepBackups = 1,                 # 保留最近 N 个产物备份（0=连刚建的也删，-1=不清理）
  [string]$Proxy,                        # 例：http://127.0.0.1:7890 / socks5://10.0.0.2:1080
  [ValidateSet('auto','artifact','release')][string]$Source = 'auto',   # 产物来源通道
  [ValidateSet('auto','desktop','cli')][string]$Flavor = 'auto',        # 装的是桌面版还是纯 CLI 版
  [switch]$NoProxy,                      # 忽略系统代理，强制直连
  [string]$BuilderRepo = 'ArthurZhu1992/hermes-prebuild',
  [string]$Upstream    = 'NousResearch/hermes-agent'
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new() } catch {}   # 中文输出别乱码
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
$script:StampTs = Get-Date -Format 'yyyyMMdd-HHmmss'
$Arch = if ([Environment]::Is64BitOperatingSystem) {
  if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
} else { 'x86' }

function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }
function Ok($m)  { Write-Host "  OK   $m" -ForegroundColor Green }
function Warn($m){ Write-Host "  !!   $m" -ForegroundColor Yellow }
function Fail($m){ Write-Host "  XX   $m" -ForegroundColor Red; exit 1 }

# ─── 交互输入 ────────────────────────────────────────────────────────────────
# 为什么不用 Read-Host：在 `irm … | iex` → `& powershell -File …` 这条启动链上，上层
# 会话已占住 PowerShell 的输入层，第二次 Read-Host 直接返回空串；脚本遂把「读不到输入」
# 误判成「用户没输入」，把人踢回菜单。实测复现：
#   printf '4\n' | powershell -Command '$a=Read-Host 1; $b=Read-Host 2'   →  b 是空串
# [Console]::ReadLine() 走原始控制台：EOF 返回 $null，用户敲空行返回 ''，两者可分，
# 因此能给出「输入已关闭，请改用参数」这种准确提示，而不是假装用户没输入。
function Read-Answer([string]$Prompt) {
  Write-Host ("{0}: " -f $Prompt) -NoNewline
  $line = $null
  try { $line = [Console]::ReadLine() } catch { Write-Host ''; return '' }
  if ($null -eq $line) { Write-Host ''; return $null }      # EOF：stdin 已关闭
  return $line.Trim()
}

function Show-InputClosed {
  Say ''
  Warn '读不到键盘输入：当前会话的 stdin 已关闭（第二次读输入就到 EOF）。'
  Say '  典型原因：`irm … | iex` 把脚本当表达式注入，上层会话占住了输入层。' 'Yellow'
  Say '  绕过菜单，直接用参数跑：' 'Yellow'
  $self = if ($PSCommandPath) { $PSCommandPath } else { '<hermes-update.ps1>' }
  Say ("    powershell -NoProfile -ExecutionPolicy Bypass -File `"{0}`" -Ref <tag> -Yes" -f $self) 'Cyan'
  Say '  桌面还开着就再加 -KillDesktop；只想看有没有产物就加 -CheckOnly。' 'DarkGray'
}

# ─── 原生程序调用助手 ────────────────────────────────────────────────────────
# 踩过的坑：PowerShell（5.1 报 NativeCommandError，7.x 报 NativeCommandFailed）会把
# 「被重定向的原生命令 stderr」包成 ErrorRecord；脚本全局 $ErrorActionPreference='Stop'
# 时这条记录就是终止错误。而 git checkout 的 "Previous HEAD position was ..."、
# git rev-parse 的 warning 都是正常提示 —— 于是脚本会在操作已成功的情况下被打断。
# 这里把 stderr 落到临时文件、stdout 单独收集，从机制上绕开，同时保留退出码。
function Invoke-Native {
  param([Parameter(Mandatory)][scriptblock]$Command)
  $errFile = [IO.Path]::GetTempFileName()
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $out  = & $Command 2>$errFile
    $code = $LASTEXITCODE
  } finally { $ErrorActionPreference = $prev }
  $err = ''
  if (Test-Path $errFile) {
    $err = "$(Get-Content $errFile -Raw -ErrorAction SilentlyContinue)".Trim()
    Remove-Item $errFile -Force -ErrorAction SilentlyContinue
  }
  [pscustomobject]@{
    Text     = ((@($out) | ForEach-Object { "$_" }) -join "`n").Trim()
    Err      = $err
    ExitCode = $code
  }
}

# ─── 0. 代理 ────────────────────────────────────────────────────────────────
function Get-SystemProxy {
  # 1) 环境变量优先（HTTPS_PROXY / ALL_PROXY / HTTP_PROXY，大小写都看）
  foreach ($n in @('HTTPS_PROXY','https_proxy','ALL_PROXY','all_proxy','HTTP_PROXY','http_proxy')) {
    $v = [Environment]::GetEnvironmentVariable($n)
    if ($v) { return @{ Url = $v; Source = "环境变量 $n" } }
  }
  # 2) Windows 系统代理（设置 → 网络 → 代理）
  $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
  try {
    $p = Get-ItemProperty -Path $key -ErrorAction Stop
    if ([int]$p.ProxyEnable -eq 1 -and $p.ProxyServer) {
      $raw = [string]$p.ProxyServer
      $url = $null
      if ($raw -match '(?i)(?:^|;)\s*(?:https?|socks)=([^;]+)') { $url = $Matches[1] }
      elseif ($raw -notmatch '=') { $url = $raw }
      if ($url) {
        if ($url -notmatch '^[a-z0-9]+://') { $url = "http://$url" }
        return @{ Url = $url; Source = '系统代理(注册表)' }
      }
    }
  } catch {}
  @{ Url = $null; Source = '无（直连）' }
}

function Resolve-Proxy {
  if ($NoProxy) { return @{ Url = $null; Source = '已禁用(--NoProxy)' } }
  if ($Proxy) {
    $u = $Proxy
    if ($u -notmatch '^[a-z0-9]+://') { $u = "http://$u" }     # 只输 ip:端口 时默认 http
    return @{ Url = $u; Source = '命令行 --Proxy' }
  }
  Get-SystemProxy
}

function Set-ProxyEnv($url) {
  if (-not $url) {
    foreach ($n in @('HTTPS_PROXY','HTTP_PROXY','ALL_PROXY','https_proxy','http_proxy','all_proxy')) {
      [Environment]::SetEnvironmentVariable($n, $null)
    }
    return
  }
  foreach ($n in @('HTTPS_PROXY','HTTP_PROXY','ALL_PROXY')) { [Environment]::SetEnvironmentVariable($n, $url) }
  $env:NO_PROXY = 'localhost,127.0.0.1,::1'
}

function Test-Proxy($url) {
  if (-not $url) { return $true }
  Say "  探测代理 $url ..." 'Gray'
  $errFile = [IO.Path]::GetTempFileName()
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'      # 原生程序写 stderr 时别被 Stop 当成终止错误
  try {
    $code = & curl.exe -sS -o NUL -w '%{http_code}' -x $url --connect-timeout 10 --max-time 20 https://api.github.com/ 2>$errFile
  } finally {
    $ErrorActionPreference = $prevEap
    if (Test-Path $errFile) { Remove-Item $errFile -Force -ErrorAction SilentlyContinue }
  }
  if ("$code" -eq '200') { Ok '代理可用（api.github.com → 200）'; return $true }
  Warn "代理没通（返回 '$code'）：可以用 -Proxy 换一个，或 -NoProxy 强制直连"
  return $false
}

# ─── 1. 探测 ────────────────────────────────────────────────────────────────
function Get-HermesInstall {
  $home_ = if ($env:HERMES_HOME) { $env:HERMES_HOME } else { Join-Path $env:LOCALAPPDATA 'hermes' }
  $dir   = Join-Path $home_ 'hermes-agent'
  $info = [ordered]@{
    Home        = $home_
    Dir         = $dir
    Exists      = (Test-Path $dir)
    Version     = 'unknown'
    Commit      = 'unknown'
    Channel     = 'unknown'
    Payload     = 'unknown'
    UpdateMech  = 'unknown'
    Desktop     = $false
    DesktopExe  = $null
    NodePin     = 'unknown'
    Cli         = (Get-Command hermes -ErrorAction SilentlyContinue).Source
  }
  if (-not $info.Exists) { return [pscustomobject]$info }

  $stamp = Join-Path $dir 'install-stamp.json'
  if (Test-Path $stamp) {
    $s = Get-Content $stamp -Raw | ConvertFrom-Json
    $info.Version    = $s.displayVersion
    $info.Commit     = $s.commit
    $info.Payload    = $s.payload
    $info.UpdateMech = $s.updateMechanism
    if ($s.branch) { $info.Channel = $s.branch }
    # 没记录渠道时按 stamp 推：distance=0 说明正好停在某个 release tag 上（stable），
    # 否则是在 tag 之后的 commit 上（main）。config.yaml 里的记录优先。
    if ($info.Channel -eq 'unknown' -and $null -ne $s.distance) {
      $info.Channel = if ([int]$s.distance -eq 0) { 'stable' } else { 'main' }
    }
  } else {
    $info.Payload = 'legacy'
  }
  $cfg = Join-Path $home_ 'config.yaml'
  if (Test-Path $cfg) {
    $m = Select-String -Path $cfg -Pattern '^\s+channel:\s*(\S+)' | Select-Object -First 1
    if ($m) { $info.Channel = $m.Matches[0].Groups[1].Value.Trim('"',"'") }
  }
  $lock = Join-Path $dir 'pm/lock.json'
  if (Test-Path $lock) {
    try { $info.NodePin = (Get-Content $lock -Raw | ConvertFrom-Json).packages.node.version } catch {}
  }
  $exe = Join-Path $dir 'apps/desktop/release/win-unpacked/Hermes.exe'
  if (Test-Path $exe) { $info.Desktop = $true; $info.DesktopExe = $exe }
  [pscustomobject]$info
}

function Show-Install($i) {
  Say ''
  Say '── 本机 Hermes 安装 ─────────────────────────────────────────────' 'Cyan'
  Say ("  HERMES_HOME : {0}" -f $i.Home)
  Say ("  安装目录    : {0}" -f $(if ($i.Exists) { $i.Dir } else { "$($i.Dir)  (不存在)" }))
  Say ("  版本        : {0}" -f $i.Version)
  Say ("  commit      : {0}" -f $i.Commit)
  Say ("  渠道        : {0}" -f $i.Channel)
  Say ("  形态        : payload={0}  updateMechanism={1}" -f $i.Payload, $i.UpdateMech)
  Say ("  桌面壳      : {0}" -f $(if ($i.Desktop) { "有 ($($i.DesktopExe))" } else { '无（纯 CLI）' }))
  Say ("  Node 版本   : {0}" -f $i.NodePin)
  $rootDrive = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($i.Home))
  $free = ([IO.DriveInfo]::new($rootDrive)).AvailableFreeSpace / 1GB
  Say ("  磁盘余量    : {0:N1} GB" -f $free)
  Say '-----------------------------------------------------------------' 'Cyan'
}

# ─── 2. 目标版本 ────────────────────────────────────────────────────────────
function Get-Token {
  foreach ($n in @('GITHUB_TOKEN','GH_TOKEN')) {
    $v = [Environment]::GetEnvironmentVariable($n)
    if ($v) { return $v.Trim() }
  }
  if (Get-Command gh -ErrorAction SilentlyContinue) {
    $t = (Invoke-Native { & gh auth token }).Text
    if ($t) { return $t }
  }
  return ''      # 没有也能用：release 通道匿名可下，公开 API 匿名 60 次/小时
}

function Api-Get([string]$path) {
  $h = @{ Accept = 'application/vnd.github+json'; 'User-Agent' = 'hermes-prebuild' }
  if ($script:Token) { $h['Authorization'] = "token $($script:Token)" }
  Invoke-RestMethod -Uri "https://api.github.com/$path" -Headers $h -TimeoutSec 90 -ErrorAction Stop
}

function Resolve-TargetSha($i, [string]$want) {
  $script:Token = Get-Token
  if ($want) {
    try { $sha = (Api-Get "repos/$Upstream/commits/$want").sha } catch { Fail "解析不了 ref '$want'（上游不存在这个分支/tag/SHA）" }
    return @{ Ref = $want; Sha = $sha.Trim() }
  }
  if ($i.Channel -eq 'stable') {
    $tag = (Api-Get "repos/$Upstream/releases/latest").tag_name
    $sha = (Api-Get "repos/$Upstream/commits/$tag").sha
    return @{ Ref = $tag; Sha = $sha.Trim() }
  }
  $sha = (Api-Get "repos/$Upstream/commits/main").sha
  @{ Ref = 'main'; Sha = $sha.Trim() }
}

# 产物是按「目标 ref 的 pm/lock.json node pin」编的，不是按目标机当前装的 pin：
# 跨版本升级时本机 pin 必然是旧的（v1.0.6→v1.0.8 实测 26.12.1→26.15.1），
# 拿本机 pin 去比 manifest.node 会把正确产物判成不匹配（假阴性，什么都不做）。
function Get-TargetNodePin($i, $target) {
  if ($script:TargetNodePinCache -and $script:TargetNodePinCache.Sha -eq $target.Sha) {
    return $script:TargetNodePinCache.Pin
  }
  $pin = 'unknown'
  # 1) 本地 git 对象库（Ensure-SourceTree 之后目标 commit 已在库里）
  try {
    $d = $i.Dir; $spec = "$($target.Sha):pm/lock.json"
    $sb = { & git -C $d show $spec }.GetNewClosure()
    $r = Invoke-Native $sb
    if ($r.ExitCode -eq 0 -and $r.Text) {
      $pin = ($r.Text | ConvertFrom-Json).packages.node.version
      if (-not $pin) { $pin = 'unknown' }
    }
  } catch { $pin = 'unknown' }
  # 2) 远端 raw（直链 + jsdelivr 镜像）
  if ($pin -eq 'unknown') {
    $tmp = Join-Path $env:TEMP ("hermes-lock-$($target.Sha.Substring(0, 12)).json")
    $curlProxy = @(); if ($script:ProxyUrl) { $curlProxy = @('-x', $script:ProxyUrl) }
    foreach ($u in @(
        "https://raw.githubusercontent.com/$Upstream/$($target.Sha)/pm/lock.json",
        "https://cdn.jsdelivr.net/gh/$Upstream@$($target.Sha)/pm/lock.json")) {
      Remove-Item $tmp -Force -ErrorAction SilentlyContinue
      & curl.exe -fsSL @curlProxy --connect-timeout 20 --retry 2 --retry-delay 2 -o $tmp $u
      if ($LASTEXITCODE -eq 0 -and (Test-Path $tmp)) {
        try { $pin = (Get-Content $tmp -Raw | ConvertFrom-Json).packages.node.version } catch { $pin = 'unknown' }
      }
      Remove-Item $tmp -Force -ErrorAction SilentlyContinue
      if ($pin -and $pin -ne 'unknown') { break }
      $pin = 'unknown'
    }
  }
  if ($pin -and $pin -ne 'unknown') {
    $script:TargetNodePinCache = @{ Sha = $target.Sha; Pin = $pin }
  } else { $pin = 'unknown' }
  return $pin
}

# ─── 3. 找产物 ──────────────────────────────────────────────────────────────
function Find-Artifact($i, $short) {
  $kind = if ($i.Desktop) { "hermes-win-$Arch-$short" } else { "hermes-cli-win-$Arch-$short" }
  $resp = Api-Get "repos/$BuilderRepo/actions/artifacts?per_page=100"
  $hit = @($resp.artifacts | Where-Object { $_.name -eq $kind -and -not $_.expired } | Sort-Object id -Descending)[0]
  if (-not $hit) { return $null }
  [pscustomobject]@{ Id = $hit.id; Name = $hit.name; Expired = $hit.expired; Size = [int64]$hit.size_in_bytes; Kind = 'artifact'; Url = $null }
}

# release 通道：资产名 = <artifact 名>.zip
# 发布结构：只有稳定版一条线 —— tag = 版本号本身（v0.23.1），永久保留，回退锚点。
#           main / 分支的滚动产物已停出，main 渠道没有预编译可命中。
function Find-ReleaseAsset($i, $short, $ref) {
  $kind = if ($i.Desktop) { "hermes-win-$Arch-$short" } else { "hermes-cli-win-$Arch-$short" }
  $zipName = "$kind.zip"
  $slugs = @()
  if ($ref -match '^v') { $slugs += $ref }
  if ($slugs.Count -eq 0) {
    Say ("  目标 ref「{0}」不是正式版 tag —— 预编译只出稳定版，这条渠道没有产物（用 --set-channel stable 或让 update 本地编译）" -f $ref)
    return $null
  }
  foreach ($slug in $slugs) {
    try { $rel = Api-Get "repos/$BuilderRepo/releases/tags/$slug" } catch { continue }
    $a = @($rel.assets | Where-Object { $_.name -eq $zipName })[0]
    if (-not $a) { continue }
    Say ("  命中 release「{0}」" -f $slug)
    # Id 非空 → 下载走 api.github.com/releases/assets/<id>（github.com 在国内常整段不通）
    return [pscustomobject]@{
      Id = [int64]$a.id; Name = $a.name; Expired = $false; Size = [int64]$a.size
      Kind = 'release'; Url = $a.browser_download_url
    }
  }
  return $null
}

function Locate-Payload($i, $short, $ref) {
  switch ($Source.ToLower()) {
    'artifact' { Find-Artifact $i $short }
    'release'  { Find-ReleaseAsset $i $short $ref }
    default {
      $a = Find-ReleaseAsset $i $short $ref
      if (-not $a) { $a = Find-Artifact $i $short }
      $a
    }
  }
}

# ─── 4. 下载 + 校验 ─────────────────────────────────────────────────────────
function Get-Artifact($art) {
  $tmp = Join-Path $env:TEMP "hermes-prebuild-$($art.Id)"
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force -Path $tmp | Out-Null
  $zip = Join-Path $tmp 'payload.zip'
  $token = $script:Token
  Say ("  下载 {0}（{1:N0} MB，通道={2}）..." -f $art.Name, ($art.Size / 1MB), $art.Kind)
  $curlProxy = @()
  if ($script:ProxyUrl) { $curlProxy = @('-x', $script:ProxyUrl) }
  if ($art.Kind -eq 'release') {
    $ok = $false
    if ($art.Id) {
      $hdr = @('-H', 'Accept: application/octet-stream')
      if ($token) { $hdr += @('-H', "Authorization: token $token") }
      & curl.exe -fsSL @curlProxy @hdr --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 `
        -o $zip "https://api.github.com/repos/$BuilderRepo/releases/assets/$($art.Id)"
      $ok = ($LASTEXITCODE -eq 0)
    }
    if (-not $ok) {
      & curl.exe -fsSL @curlProxy --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 `
        -o $zip $art.Url
    }
  } else {
    & curl.exe -fsSL @curlProxy -H "Authorization: token $token" -H "Accept: application/zip" `
      --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 `
      -o $zip "https://api.github.com/repos/$BuilderRepo/actions/artifacts/$($art.Id)/zip"
  }
  if ($LASTEXITCODE -ne 0) { Fail "下载失败（curl 退出码 $LASTEXITCODE）" }
  $x = Join-Path $tmp 'x'
  Expand-Archive -Path $zip -DestinationPath $x -Force
  # 产物 zip 顶层带一层目录（artifact 名 / release 资产名）→ manifest.json 不在根上，降一层
  if (-not (Test-Path (Join-Path $x 'manifest.json'))) {
    $mj = Get-ChildItem -Path $x -Filter 'manifest.json' -Recurse -Depth 2 -File |
          Select-Object -First 1
    if ($mj) { $x = $mj.Directory.FullName }
  }
  Ok ("已解包到 {0}" -f $x)
  $x
}

function Verify-Payload($root, $target, $i) {
  $bad = @()
  $man = Join-Path $root 'manifest.json'
  if (-not (Test-Path $man)) { $bad += 'manifest.json 缺失' }
  else {
    $m = Get-Content $man -Raw | ConvertFrom-Json
    if ($m.sha -ne $target.Sha) { $bad += "manifest.sha=$($m.sha) != 目标 $($target.Sha)" }
    if ($m.platform -ne 'win32')  { $bad += "manifest.platform=$($m.platform) 不是 win32" }
    if ($m.arch -ne $Arch)        { $bad += "manifest.arch=$($m.arch) 不是 $Arch" }
    if ($m.node) {
      # 基准是目标 ref 的 node pin（产物就是按它编的）；本机当前 pin 跨版本时必然旧
      $wantNode = Get-TargetNodePin $i $target
      if ($wantNode -ne 'unknown') {
        if ($m.node -ne $wantNode) {
          $bad += "manifest.node=$($m.node) != 目标 $($target.Ref) 的 node pin $wantNode（产物不是给这个版本编的）"
        } elseif ($i.NodePin -ne 'unknown' -and $m.node -ne $i.NodePin) {
          Ok ("  manifest.node={0} == 目标 {1} 的 pin；本机当前 pin {2}（覆盖后会先预装目标 node 再重签 receipt）" -f $m.node, $target.Ref, $i.NodePin)
        }
      } elseif ($i.NodePin -ne 'unknown' -and $m.node -ne $i.NodePin) {
        Warn ("  取不到目标 {0} 的 node pin；manifest.node={1} != 本机 pin {2} —— 不据此拦截（跨版本升级时本机 pin 本就旧）" -f $target.Ref, $m.node, $i.NodePin)
      }
    }
  }
  if ($i.Desktop) {
    $st = Join-Path $root 'apps/desktop/release/win-unpacked/resources/install-stamp.json'
    if (-not (Test-Path $st)) { $bad += 'win-unpacked/resources/install-stamp.json 缺失' }
    else {
      $s = Get-Content $st -Raw | ConvertFrom-Json
      if ($s.commit -ne $target.Sha) { $bad += "烘焙 stamp.commit=$($s.commit) != 目标 $($target.Sha)（覆盖也不会命中）" }
    }
    $exe = Join-Path $root 'apps/desktop/release/win-unpacked/Hermes.exe'
    if (-not (Test-Path $exe)) { $bad += 'win-unpacked/Hermes.exe 缺失' }
  }
  foreach ($r in @('hermes_cli/web_dist/hermes-build.json', 'ui-tui/dist/hermes-build.json',
                   'apps/desktop/dist/hermes-build.json')) {
    $p = Join-Path $root $r
    if (-not (Test-Path $p)) { if ($r -like 'apps/desktop/*' -and -not $i.Desktop) { continue }; $bad += "$r 缺失" }
  }
  if ($bad.Count) { Say '  校验未通过：' 'Red'; $bad | ForEach-Object { Say "    - $_" 'Red' }; return $false }
  Ok '校验通过：manifest / 烘焙 stamp / receipts 全部匹配'
  $true
}

# ─── 5. 备份 / 覆盖 / 回滚 ─────────────────────────────────────────────────
function Prune-Backups($i, [int]$Keep) {
  # 每次覆盖都留一个 ~495 MB 的产物备份，只增不减：跑五次就是 2.5 GB。而 -Rollback 只认
  # 最新那一个，多余的历史备份没有任何回退价值。这里按 -KeepBackups 只留最近 N 个。
  if ($Keep -lt 0) { return }
  $all = @(Get-ChildItem $i.Dir -Directory -Filter '.hermes-prebuild-backup-*' -ErrorAction SilentlyContinue |
           Sort-Object Name -Descending)
  if (-not $all -or $all.Count -le $Keep) { return }
  $drop = @($all | Select-Object -Skip $Keep)
  if (-not $drop) { return }
  foreach ($d in $drop) {
    try {
      Remove-Item $d.FullName -Recurse -Force -ErrorAction Stop
      Say ("  清理旧备份 {0}" -f $d.Name) 'DarkGray'
    } catch {
      Warn ("  旧备份删不掉（可能被占用）：{0}" -f $d.Name)
    }
  }
  Ok ("  已按 -KeepBackups {0} 清理 {1} 个旧备份" -f $Keep, $drop.Count)
}

function Backup-Current($i) {
  $bk = Join-Path $i.Dir ".hermes-prebuild-backup-$($script:StampTs)"
  New-Item -ItemType Directory -Force -Path $bk | Out-Null
  $moved = 0
  foreach ($rel in @('apps/desktop/release/win-unpacked', 'apps/desktop/dist', 'apps/desktop/build/install-stamp.json',
                     'apps/desktop/build/native-deps', 'apps/desktop/build/native-deps.prepared.json',
                     'hermes_cli/web_dist', 'ui-tui/dist')) {
    $src = Join-Path $i.Dir $rel
    if (Test-Path $src) {
      $dst = Join-Path $bk $rel
      New-Item -ItemType Directory -Force -Path (Split-Path $dst) | Out-Null
      Move-Item $src $dst; $moved++
    }
  }
  Ok ("旧产物已备份到 {0}（{1} 项）" -f $bk, $moved)
  $bk
}

function Apply-Payload($root, $i) {
  $pairs = @(
    @{ Src = 'apps/desktop/release/win-unpacked'; Dst = 'apps/desktop/release/win-unpacked' },
    @{ Src = 'apps/desktop/dist';                 Dst = 'apps/desktop/dist' },
    @{ Src = 'apps/desktop/build/install-stamp.json'; Dst = 'apps/desktop/build/install-stamp.json' },
    @{ Src = 'apps/desktop/build/native-deps';    Dst = 'apps/desktop/build/native-deps' },
    @{ Src = 'apps/desktop/build/native-deps.prepared.json'; Dst = 'apps/desktop/build/native-deps.prepared.json' },
    @{ Src = 'hermes_cli/web_dist';               Dst = 'hermes_cli/web_dist' },
    @{ Src = 'ui-tui/dist';                       Dst = 'ui-tui/dist' }
  )
  foreach ($p in $pairs) {
    $s = Join-Path $root $p.Src
    if (-not (Test-Path $s)) { continue }
    $d = Join-Path $i.Dir $p.Dst
    New-Item -ItemType Directory -Force -Path (Split-Path $d) | Out-Null
    Copy-Item $s -Destination $d -Recurse -Force
    Ok ("覆盖 {0}" -f $p.Dst)
  }
}

# CI 的 receipt 里 hash 是构建机算的：sourceHash 覆盖 .npmrc/源码树（构建过程自己会改 .npmrc），
# prepared.nativeDeps 甚至与 CI 自己上传的目录都对不上 —— 跨机器永远为 false，桌面壳会白编一遍（实测 237 s）。
# 所以覆盖后按本机源码树重签三份 receipt（hash 全部本地实算）。安全性由前面的校验兜着：
# manifest.sha == 目标 SHA、win-unpacked 烘焙 stamp.commit == 目标 SHA、且 HEAD == 目标 SHA。
function SafeShort([string]$s, [int]$n = 12) {
  if (-not $s) { return 'unknown' }
  if ($s.Length -le $n) { return $s }
  return $s.Substring(0, $n)
}

# 只认 win-unpacked 目录下的 Hermes.exe —— 用进程名匹配会把同为 hermes.exe 的 gateway 也算进去
function Get-DesktopProcesses($i) {
  if (-not $i.DesktopExe) { return @() }
  $dir = Split-Path $i.DesktopExe -Parent
  @(Get-CimInstance Win32_Process -Filter "Name='Hermes.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase) } |
    ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
}

# 菜单里的「只检查」：显示 当前版本 → 目标版本，不下载
function Show-Plan($i) {
  $cur = if ($i.Version -and $i.Version -ne 'unknown') { "v$($i.Version)" } else { 'unknown' }
  if (-not $script:PlanTarget) {
    try { $script:PlanTarget = Resolve-TargetSha $i $null }
    catch { Warn ("  解析目标版本失败：{0}" -f $_.Exception.Message); return }
  }
  $t = $script:PlanTarget
  Say ''
  Say ("  当前版本：{0}    HEAD {1}" -f $cur, (SafeShort $i.Commit)) 'Cyan'
  Say ("  目标版本：{0}    SHA  {1}" -f $t.Ref, (SafeShort $t.Sha)) 'Cyan'
  $art = Locate-Payload $i $t.Sha.Substring(0, 12) $t.Ref
  if (-not $art) {
    Warn '  没有可用产物（CI 还没编这个版本，或资产已过期）'
    Say ("  可手动触发：gh workflow run prebuild.yml -R {0} -f ref={1}" -f $BuilderRepo, $t.Ref) 'Yellow'
    return
  }
  Ok ("  产物：{0}（{1:N0} MB，{2} 通道）" -f $art.Name, ($art.Size / 1MB), $art.Kind)
  if ($i.Commit -eq $t.Sha) {
    Ok '  已是目标版本：覆盖产物 + 重签约 2 分钟，build 段 0 秒'
  } else {
    Warn '  落后于目标：脚本会先取源码快照灌 git 对象再 checkout（多 3–6 分钟）'
  }
  Say ''
}

function Show-Menu($i) {
  Say ''
  Say '--- actions -----------------------------------------------------' 'Cyan'
  Say '  1) 只检查：当前版本 vs 目标版本，看有没有对应产物（不下载、不落地）'
  Say '  2) 下载并覆盖产物（不跑 hermes update）'
  Say '  3) 下载覆盖 + 运行 hermes update（推荐）'
  Say '  4) 选一个具体 tag/SHA 再执行'
  Say '  5) 回滚到上一次备份'
  Say ("  6) 手动指定代理（当前：{0}）" -f $(if ($script:ProxyUrl) { $script:ProxyUrl } else { '直连' }))
  $desk = if ($i) { @(Get-DesktopProcesses $i) } else { @() }
  $deskNote = if ($desk.Count) { "当前 {0} 个：{1}" -f $desk.Count, ($desk.Id -join ',') } else { '当前没在运行' }
  Say ("  7) 结束 Hermes 桌面进程（{0}）" -f $deskNote) 'Yellow'
  Say '  0) 退出'
  Say '-----------------------------------------------------------------' 'Cyan'
}

function Get-NodeExe($i) {
  $tools = Join-Path $env:HERMES_HOME 'tools'
  # pin 要实时读：Ensure-SourceTree 之后 pm/lock.json 已是目标版本的，而 $i.NodePin
  # 是启动时探测到的旧值 —— 用旧 pin 会把旧 node 当首选，重签就记到旧 node 上。
  $pin = $i.NodePin
  try {
    $lock = Join-Path $i.Dir 'pm/lock.json'
    if (Test-Path $lock) {
      $p2 = (Get-Content $lock -Raw | ConvertFrom-Json).packages.node.version
      if ($p2) { $pin = $p2 }
    }
  } catch {}
  $cands = @()
  if ($pin -and $pin -ne 'unknown') {
    $cands += (Join-Path $tools "node-$pin-win32-x64/node.exe")
  }
  # 按版本号数值倒序（字符串倒序会把 26.9 排到 26.15 前面）
  $cands += @(Get-ChildItem $tools -Directory -Filter 'node-*-win32-*' -ErrorAction SilentlyContinue |
              Sort-Object @{ Expression = {
                try { [version](($_.Name -replace '^node-([0-9.]+)-.*$', '$1')) } catch { [version]'0.0.0' }
              } } -Descending |
              ForEach-Object { Join-Path $_.FullName 'node.exe' })
  foreach ($c in $cands) { if ($c -and (Test-Path $c)) { return $c } }
  $cmd = Get-Command node -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  return $null
}

# ── 目标 node 必须在重签 receipt 之前就位 ────────────────────────────────────
# receipt 绑定 process.versions.node。若先用旧 node 重签、随后 hermes update 把 node
# 升到目标 pin，hostReceipt 立刻不匹配 → productCurrent=false → build 段白编一遍。
function Get-PmPython($i) {
  $tools = Join-Path $env:HERMES_HOME 'tools'
  $cands = @(Get-ChildItem $tools -Directory -Filter 'python-*-win32-x64' -ErrorAction SilentlyContinue |
             Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'python.exe' })
  $cmd = Get-Command python -ErrorAction SilentlyContinue
  if ($cmd) { $cands += $cmd.Source }
  foreach ($c in $cands) { if ($c -and (Test-Path $c)) { return $c } }
  return $null
}

function Ensure-ToolsNode($i, $target) {
  $pin = Get-TargetNodePin $i $target
  if (-not $pin -or $pin -eq 'unknown') { Warn '  取不到目标 node pin → 跳过预装 node'; return $false }
  $exe = Join-Path (Join-Path $env:HERMES_HOME 'tools') "node-$pin-win32-x64/node.exe"
  if (Test-Path $exe) { Ok ("  目标 node {0} 已在位" -f $pin); return $true }
  # 源码树还没到目标 commit 时 pm/lock.json 还是旧 pin，此时装不到目标 node，交给 hermes update
  $lockPin = 'unknown'
  try { $lockPin = (Get-Content (Join-Path $i.Dir 'pm/lock.json') -Raw | ConvertFrom-Json).packages.node.version } catch {}
  if ($lockPin -ne $pin) {
    Warn ("  源码树 pm/lock.json pin={0} != 目标 {1} → 跳过预装 node（hermes update 会升）" -f $lockPin, $pin)
    return $false
  }
  $py = Get-PmPython $i
  if (-not $py) { Warn '  找不到 python → 跳过预装 node（重签会用旧 node）'; return $false }
  Say ("  预装目标 node {0}（pm install --tools-only）..." -f $pin) 'DarkGray'
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $out = $null; $code = 1
  try {
    Push-Location $i.Dir
    $out = & $py -m pm.cli install --tools-only 2>&1
    $code = $LASTEXITCODE
  } catch {
    Warn ("  pm install 异常：{0}" -f $_.Exception.Message)
  } finally {
    Pop-Location
    $ErrorActionPreference = $prev
  }
  if (Test-Path $exe) { Ok ("  node {0} 已就位" -f $pin); return $true }
  Warn ("  目标 node {0} 仍未就位（pm 退出码 {1}）→ 重签会用旧 node，build 段可能重编" -f $pin, $code)
  $tail = @($out | ForEach-Object { "$_" }) | Select-Object -Last 8
  if ($tail) { $tail | ForEach-Object { Say ("    {0}" -f $_) 'DarkGray' } }
  return $false
}

function Invoke-SignReceipts($i) {
  $signer = Join-Path $PSScriptRoot 'sign-receipts.mjs'
  if (-not (Test-Path $signer)) {
    Warn '  找不到 sign-receipts.mjs（脚本目录里应有一份）→ 跳过重签，build 段会照常本地编译'
    return
  }
  $node = Get-NodeExe $i
  if (-not $node) {
    Warn '  找不到目标机 node → 跳过 receipt 重签，build 段会照常本地编译'
    return
  }
  $nv = ''
  try { $nv = (& $node -v 2>$null | Out-String).Trim() } catch {}
  Say ("  用 {0} {1} 重签 receipt..." -f (Split-Path $node -Leaf), $nv) 'DarkGray'
  & $node $signer $i.Dir
  if ($LASTEXITCODE -ne 0) {
    Warn '  receipt 重签有失败项：build 段可能仍会本地编译（产物本身没问题）'
  }
}

# 换版本要 checkout 到目标 commit。partial clone（--filter=blob:none）缺 blob，bootstrap 安装
# 常常连 commit/tree 都没有 —— 所以要补的是「对象」，不是「文件」。
# release 里带 hermes-src-<tag>.pack：commit + tree + 全部 blob 一份打齐，目标机
# `git index-pack --stdin` 入库（不走连通性检查）后离线 checkout。
# 注意换行：仓库里 `*.ps1 text eol=crlf`，tar 归档给的是 CRLF、库里存 LF，所以 tar 回退路径
# 必须让 .gitattributes 生效（见下面两遍灌法），只加 --no-filters 会漏掉这批文件。
#
# 首选是 .pack（commit + tree + 全部 blob，见 Ensure-SourceTree 里 index-pack 分支）；
# tar.gz 只留给老 release 回退 —— tar 只有文件内容，补不出 commit/tree，实测灌完仍 checkout 失败。
function Get-BuilderAsset($refName, $assetName, $outFile) {
  $urls = @()
  try {
    $rel = Api-Get "repos/$BuilderRepo/releases/tags/$refName"
    $a = @($rel.assets | Where-Object { $_.name -eq $assetName })[0]
    if ($a) { $urls += $a.browser_download_url }
  } catch { }
  if ($urls.Count -eq 0) { return $false }
  $curlProxy = @(); if ($script:ProxyUrl) { $curlProxy = @('-x', $script:ProxyUrl) }
  foreach ($u in $urls) {
    Say ("  取 {0}" -f $assetName) 'DarkGray'
    & curl.exe -fsSL @curlProxy --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 -o $outFile $u
    if ($LASTEXITCODE -eq 0 -and (Test-Path $outFile) -and (Get-Item $outFile).Length -gt 1MB) { return $true }
    Remove-Item $outFile -Force -ErrorAction SilentlyContinue
  }
  return $false
}

function Ensure-SourceTree($i, $target) {
  $head = (Invoke-Native { & git -C $i.Dir rev-parse HEAD }).Text
  if ($head -eq $target.Sha) { Ok '  源码树已在目标 commit（不用补 git 对象）'; return $true }
  Say ("  源码树 HEAD {0} != 目标 {1} → 需要补 git 对象" -f $head.Substring(0, [Math]::Min(12, $head.Length)), $target.Sha.Substring(0, 12)) 'Yellow'

  if ($target.Ref -notmatch '^v') {
    Warn '  目标不是正式版 tag，定位不到源码快照；这条路径请自己 git fetch/checkout'
    return $false
  }
  $tmp = Join-Path $env:TEMP "hermes-src-$($target.Sha.Substring(0,12))"
  if ($script:PrefetchJob) {
    # 预取是后台 curl（与产物下载并行）；这里只等它落地，别把刚下的文件删掉
    Say '  等预取的源码对象包...' 'DarkGray'
    $script:PrefetchJob.WaitForExit()
    $script:PrefetchJob = $null
  } else {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
  New-Item -ItemType Directory -Force -Path $tmp | Out-Null
  $tar = Join-Path $tmp 'src.tar.gz'

  # ── 首选：对象 pack（commit + tree + 全部 blob）────────────────────────────
  # tar 只有文件内容，hash-object 只能造 blob；tree 要目录结构+mode+子对象 OID、
  # commit 要 tree+parent+作者时间戳，都反推不出来 → 老方案灌完仍 checkout 失败。
  $pack = Join-Path $tmp 'src.pack'
  $havePack = (Test-Path $pack) -and ((Get-Item $pack).Length -gt 1MB)
  if (-not $havePack) {
    $havePack = Get-BuilderAsset $target.Ref "hermes-src-$($target.Ref).pack" $pack
  }
  if ($havePack) {
    Ok ("  对象包 {0:N0} MB" -f ((Get-Item $pack).Length / 1MB))
    # stdin 必须走文件重定向（Start-Process -RedirectStandardInput），不能过 PowerShell 管道：
    # 5.1 的管道会给二进制加 BOM，pack 直接损坏。
    $ip = Start-Process -FilePath 'git' `
            -ArgumentList @('-C', $i.Dir, 'index-pack', '--stdin', '--keep') `
            -RedirectStandardInput $pack `
            -RedirectStandardOutput (Join-Path $tmp 'index.out') `
            -RedirectStandardError  (Join-Path $tmp 'index.err') `
            -NoNewWindow -Wait -PassThru
    if ($ip.ExitCode -ne 0) {
      Warn ("  index-pack 退出码 {0}（继续，以 checkout 结果为准）" -f $ip.ExitCode)
      $ie = Get-Content (Join-Path $tmp 'index.err') -TotalCount 2 -ErrorAction SilentlyContinue
      if ($ie) { ($ie | Select-Object -First 2) | ForEach-Object { Say (("    {0}" -f $_)) 'DarkGray' } }
    }
    Invoke-Native { & git -C $i.Dir checkout -f $target.Sha } | Out-Null
    $nowPack = (Invoke-Native { & git -C $i.Dir rev-parse HEAD }).Text
    if ($nowPack -eq $target.Sha) {
      Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
      Ok '  源码树已对齐目标 commit（全程离线）'
      return $true
    }
    Warn '  对象 pack 入库后 checkout 仍失败（pack 与目标 SHA 不匹配？）'
    return $false
  }

  # ── 回退：tar.gz（老 release / 上游 archive，只能补 blob）──────────────────
  $asset = "hermes-src-$($target.Ref).tar.gz"

  $got = Get-BuilderAsset $target.Ref $asset $tar
  if (-not $got) {
    # release 里没有（老版本构建时还没有 build-src job）→ 回退上游官方 archive，同 tag 同内容、前缀一致
    Say ("  release 里没有 {0}，回退上游官方 archive" -f $asset) 'DarkGray'
    $curlProxy = @(); if ($script:ProxyUrl) { $curlProxy = @('-x', $script:ProxyUrl) }
    & curl.exe -fsSL @curlProxy --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 -o $tar "https://codeload.github.com/$Upstream/tar.gz/refs/tags/$($target.Ref)"
    if ($LASTEXITCODE -eq 0 -and (Test-Path $tar) -and (Get-Item $tar).Length -gt 1MB) { $got = $true }
  }
  if (-not $got) {
    Warn '  取不到源码快照（release 与上游 archive 都失败）'
    Warn '  → 需要网络；或手工把 tar.gz 放到本目录后重跑'
    return $false
  }
  Ok (("  已下载 {0:N0} MB（旧格式：只能补 blob）" -f ((Get-Item $tar).Length / 1MB)))

  Say '  解包 ...' 'DarkGray'
  $ErrorActionPreference = 'Continue'   # 原生程序写 stderr 不该终止脚本（配合 Stop 会抛 NativeCommandError）
  & tar -xzf $tar -C $tmp 2>$null
  $tarCode = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  if ($tarCode -ne 0) { Warn '  tar 解包失败'; return $false }
  $srcDir = @(Get-ChildItem $tmp -Directory | Where-Object { $_.Name -like 'hermes-agent-*' })[0]
  if (-not $srcDir) { Warn '  解包后找不到源码目录'; return $false }

  Say '  灌对象（git hash-object -w）...' 'DarkGray'
  Push-Location $srcDir.FullName
  try {
    $list = @(Get-ChildItem -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object {
      $_.FullName.Substring($srcDir.FullName.Length + 1) -replace '\\', '/'
    })
    Say ("    文件数 {0}" -f $list.Count) 'DarkGray'

    # 关键：PowerShell 5.1 往原生程序灌管道会带 UTF-8 BOM，git 把 BOM 当成路径首字符 →
    #   fatal: could not open '﻿.coderabbit.yaml'（实测踩过）。
    # 所以写一份无 BOM 的清单文件，再用 Start-Process 重定向 stdin，完全不经过 PowerShell 管道。
    $listFile = Join-Path $tmp 'filelist.txt'
    [IO.File]::WriteAllLines($listFile, $list, (New-Object System.Text.UTF8Encoding($false)))

    # 两遍，幂等：
    # ① 带 filter —— 让 .gitattributes 生效（`*.ps1 text eol=crlf` 会把归档里的 CRLF 规范回库内 LF）
    # ② --no-filters —— 兜底：归档已是库内字节时同样能补
    $passes = @(
      @{ Name = '带 filter';    Extra = @() },
      @{ Name = '--no-filters'; Extra = @('--no-filters') }
    )
    foreach ($pass in $passes) {
      $gitArgs = @("--git-dir=$($i.Dir)/.git", 'hash-object', '-w') + $pass.Extra + @('--stdin-paths')
      $gp = Start-Process -FilePath 'git' -ArgumentList $gitArgs `
              -RedirectStandardInput $listFile `
              -RedirectStandardOutput (Join-Path $tmp 'hashes.out') `
              -RedirectStandardError  (Join-Path $tmp 'hashes.err') `
              -NoNewWindow -Wait -PassThru
      if ($gp.ExitCode -ne 0) {
        Warn ("    灌对象（{0}）退出码 {1}" -f $pass.Name, $gp.ExitCode)
        $err = Get-Content (Join-Path $tmp 'hashes.err') -TotalCount 3 -ErrorAction SilentlyContinue
        if ($err) { ($err | Select-Object -First 3) | ForEach-Object { Say ("      {0}" -f $_) 'DarkGray' } }
      }
    }
  } finally { Pop-Location }

  Say ("  checkout -f {0} ..." -f $target.Sha.Substring(0, 12)) 'DarkGray'
  $co = Invoke-Native { & git -C $i.Dir checkout -f $target.Sha }
  if ($co.ExitCode -ne 0) {
    Warn ("  checkout 退出码 {0}" -f $co.ExitCode)
    if ($co.Err) { ($co.Err -split "`n" | Select-Object -First 3) | ForEach-Object { Say ("    {0}" -f $_) 'DarkGray' } }
    return $false
  }
  $now = (Invoke-Native { & git -C $i.Dir rev-parse HEAD }).Text
  if ($now -ne $target.Sha) {
    Warn ("  checkout 没成功（HEAD 仍是 {0}），多半还有 blob 缺失" -f $now)
    Warn '  → 补的办法：git -C <安装目录> fetch origin <tag>，或把 tar 里的文件再灌一遍'
    return $false
  }
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Ok '  源码树已对齐目标 commit（全程离线）'
  $true
}

function Invoke-Rollback($i) {
  $bks = Get-ChildItem $i.Dir -Directory -Filter '.hermes-prebuild-backup-*' | Sort-Object Name -Descending
  if (-not $bks) { Fail '没有可回滚的备份' }
  $bk = $bks[0].FullName
  Say ("回滚到 {0}" -f $bk) 'Yellow'
  foreach ($rel in @('apps/desktop/release/win-unpacked', 'apps/desktop/dist', 'apps/desktop/build/install-stamp.json',
                     'apps/desktop/build/native-deps', 'apps/desktop/build/native-deps.prepared.json',
                     'hermes_cli/web_dist', 'ui-tui/dist')) {
    $src = Join-Path $bk $rel
    if (-not (Test-Path $src)) { continue }
    $dst = Join-Path $i.Dir $rel
    Remove-Item $dst -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path (Split-Path $dst) | Out-Null
    Move-Item $src $dst
    Ok ("恢复 {0}" -f $rel)
  }
}

# ─── gateway 状态自愈 ────────────────────────────────────────────────────────
# hermes update 的第一步是 pause 各 profile 的 gateway，靠 get_running_pid_identity_strict
# 读 gateway.pid 与 gateway.lock 两份 JSON 记录并要求彼此一致。任一份被外力写坏（实测见过
# gateway.lock 开头的 {" 被替换成 CRLF、hermes_home 被整体小写，JSON 直接解析失败），update
# 立刻抛 "gateway PID or lock metadata is malformed" 并中止 —— 而产物此时其实已经覆盖好了，
# 等于白跑一趟，还得手工救。这里在 update 之前先体检：坏的那份用另一份重建。
function Read-GatewayRecord($Path) {
  if (-not (Test-Path $Path)) { return $null }
  try { return (Get-Content $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop) }
  catch { return $null }
}

function Repair-GatewayState($i) {
  $pidPath  = Join-Path $i.Home 'gateway.pid'
  $lockPath = Join-Path $i.Home 'gateway.lock'
  if (-not (Test-Path $pidPath) -and -not (Test-Path $lockPath)) { return }

  $recPid  = Read-GatewayRecord $pidPath
  $recLock = Read-GatewayRecord $lockPath
  if ($recPid -and $recLock) { return }                 # 两份都正常，什么都不做
  $good = if ($recPid) { $recPid } elseif ($recLock) { $recLock } else { $null }
  if (-not $good) {
    Warn '  gateway.pid 与 gateway.lock 都读不出 JSON，跳过自愈（交给 hermes 自己重建）'
    return
  }
  # 与 hermes 的写法对齐：紧凑 JSON + hermes_home 小写（对应 atomic_json_write 的格式）
  $copy = $good | Select-Object *
  if ($copy.PSObject.Properties.Name -contains 'hermes_home') {
    $copy.hermes_home = "$($copy.hermes_home)".ToLower()
  }
  $json = $copy | ConvertTo-Json -Compress -Depth 6
  foreach ($p in @($pidPath, $lockPath)) {
    if (Read-GatewayRecord $p) { continue }
    $name = Split-Path $p -Leaf
    try {
      if (Test-Path $p) {
        $bak = "$p.broken-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Move-Item $p $bak -Force
        Warn ("  {0} 记录损坏，已备份 {1} 并按另一份重建" -f $name, (Split-Path $bak -Leaf))
      } else {
        Warn ("  {0} 缺失，已按另一份记录重建" -f $name)
      }
      [IO.File]::WriteAllText($p, $json, (New-Object Text.UTF8Encoding($false)))
    } catch {
      Warn ("  {0} 自愈失败：{1}" -f $name, $_.Exception.Message)
    }
  }
  if ((Read-GatewayRecord $pidPath) -and (Read-GatewayRecord $lockPath)) {
    Ok '  gateway 状态已修复（update 的 pause 步骤不会再因 malformed 中止）'
  }
}

function Assert-DesktopClosed($i) {
  if (-not $i.Desktop) { return }
  $procs = @(Get-DesktopProcesses $i)
  if ($procs.Count -eq 0) { return }

  Warn ("Hermes 桌面正在运行（pid {0}）" -f ($procs.Id -join ','))
  Say '  Windows 会锁住 win-unpacked 里的 exe，必须先退出。' 'Yellow'

  if ($KillDesktop) {
    Say '  按 -KillDesktop 结束这些进程...' 'Yellow'
    $procs | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $left = @(Get-DesktopProcesses $i)
    if ($left.Count) { Fail ("仍有 {0} 个桌面进程没退出，请手动结束" -f $left.Count) }
    Ok '已结束桌面进程'
    return
  }
  if ($Yes) {
    Warn '当前是 -Yes 非交互模式，脚本不会替你结束进程（避免默默丢掉未保存内容）。'
    Say '  要么先关掉桌面窗口，要么显式加 -KillDesktop：' 'Yellow'
    $self = if ($PSCommandPath) { $PSCommandPath } else { '<hermes-update.ps1>' }
    Say ("    powershell -NoProfile -ExecutionPolicy Bypass -File `"{0}`" -Ref <tag> -Yes -KillDesktop" -f $self) 'Cyan'
    Fail '已停止（桌面进程仍在运行）'
  }

  Say '    1) 我自己去关（脚本退出，关好再重跑）'
  Say '    2) 现在结束这些进程（未保存的内容会丢）'
  Say '    0) 取消'
  $sel = Read-Answer '  选择'
  if ($null -eq $sel) { Show-InputClosed; Fail '已取消（读不到输入）' }
  switch ($sel) {
    '2' {
      $procs | Stop-Process -Force -ErrorAction SilentlyContinue
      Start-Sleep -Seconds 3
      $left = @(Get-DesktopProcesses $i)
      if ($left.Count) { Fail ("仍有 {0} 个桌面进程没退出，请手动结束" -f $left.Count) }
      Ok '已结束桌面进程，继续'
    }
    default { Fail '已取消（退出桌面后重跑即可）' }
  }
}

# ─── 主流程 ────────────────────────────────────────────────────────────────
$i = Get-HermesInstall
# -Flavor 覆盖自动探测：桌面版取 hermes-<os>-<arch>-<sha>.zip，纯 CLI 版取 hermes-cli-<os>-<arch>-<sha>.zip
if ($Flavor -ne 'auto') {
  $wantDesktop = ($Flavor -eq 'desktop')
  if ($i.Desktop -ne $wantDesktop) {
    Warn ("按 -Flavor {0} 强制按{1}处理（自动探测结果是{2}）" -f $Flavor, $(if ($wantDesktop) {'桌面版'} else {'纯 CLI 版'}), $(if ($i.Desktop) {'桌面版'} else {'纯 CLI 版'}))
    $i.Desktop = $wantDesktop
  }
}
Show-Install $i
if ($i.Payload -eq 'legacy') {
  Warn '这台是老安装（没有 install-stamp.json）：产物可能对不上，建议先正常跑一次 hermes update 再回来用本脚本'
}

# 代理：命令行 > 系统设置 > 直连
$px = Resolve-Proxy
$script:ProxyUrl = $px.Url
Set-ProxyEnv $px.Url
Say ''
Say ("代理        : {0}  [{1}]" -f $(if ($px.Url) { $px.Url } else { '直连' }), $px.Source) 'Cyan'
if ($px.Url) {
  if (-not (Test-Proxy $px.Url)) {
    if ($Diagnose) {
      Warn '诊断模式：不提示，本次按直连继续'
      $script:ProxyUrl = $null; Set-ProxyEnv $null
    } elseif ($Yes) {
      Fail '代理不可用，且处于 -Yes 非交互模式；换 -Proxy 或加 -NoProxy'
    } else {
      $q = Read-Answer '代理不通，改用直连继续？(y/N)'
      if ($null -eq $q) { Show-InputClosed; return }
      if ($q -match '^[Yy]') { $script:ProxyUrl = $null; Set-ProxyEnv $null; Say '  改为直连' 'Yellow' }
      else { return }
    }
  }
}

if ($Rollback) { Invoke-Rollback $i; return }
if ($Diagnose) {
  Show-Menu $i
  return
}

# 菜单循环：选 1（只检查）/6（代理）/7（结束桌面进程）后回到菜单，选 2/3/4 才进主流程
if (-not $Ref -and -not $Yes) {
  $go = $false
  while (-not $go) {
    Show-Menu $i
    $sel = Read-Answer '选择'
    if ($null -eq $sel) { Show-InputClosed; return }
    switch ($sel) {
      '1' { Show-Plan $i }
      '2' { $SkipUpdate = $true; $go = $true }
      '3' { $go = $true }
      '4' {
        $k = Read-Answer '  输入 tag / 分支 / SHA（如 v0.23.3）'
        if ($null -eq $k) { Show-InputClosed; return }
        if ($k) { $Ref = $k; $go = $true } else { Say '  没输入，回到菜单' 'Yellow' }
      }
      '5' { Invoke-Rollback $i; return }
      '6' {
        $p = Read-Answer '  输入代理（ip:端口 或 http://ip:端口 / socks5://ip:端口，留空=直连）'
        if ($null -eq $p) { Show-InputClosed; return }
        if ($p) {
          $u = if ($p -match '^[a-z0-9]+://') { $p } else { "http://$p" }
          $script:ProxyUrl = $u; Set-ProxyEnv $u
          if (-not (Test-Proxy $u)) { Warn '代理不通，仍会尝试（下载失败会报错）' }
        } else { $script:ProxyUrl = $null; Set-ProxyEnv $null; Say '  已改为直连' 'Yellow' }
      }
      '7' {
        $dp = @(Get-DesktopProcesses $i)
        if (-not $dp.Count) { Say '  桌面没在运行，无需结束' 'Yellow'; continue }
        Say ("  结束 {0} 个 Hermes 进程（pid {1}）..." -f $dp.Count, ($dp.Id -join ',')) 'Yellow'
        $dp | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        $left = @(Get-DesktopProcesses $i)
        if ($left.Count) {
          Warn ("仍有 {0} 个进程没退出（pid {1}），请手动结束" -f $left.Count, ($left.Id -join ','))
        } else { Ok '已结束桌面进程' }
      }
      '0' { return }
      default { Say '  无效选择' 'Yellow' }
    }
  }
}

$target = Resolve-TargetSha $i $Ref
Say ''
Say ("目标：{0} @ {1}" -f $target.Ref, $target.Sha.Substring(0, 12)) 'Cyan'
if ($i.Commit -eq $target.Sha) { Warn '本机已经在这个 commit 上，覆盖没有意义（除非产物丢了）' }

# 先把「桌面还开着」挡在下载之前：否则白下 200 MB 才被断言拦下（实测踩过）
if (-not $DryRun -and -not $CheckOnly) { Assert-DesktopClosed $i }

$art = Locate-Payload $i $target.Sha.Substring(0, 12) $target.Ref
if (-not $art) {
  Warn ("找不到产物 {0}（CI 可能还没编这个 SHA，或已过期）" -f $target.Sha.Substring(0, 12))
  Say '  处理：在 hermes-prebuild 上手动 dispatch：' 'Yellow'
  Say ("    gh workflow run prebuild.yml -R {0} -f ref={1}" -f $BuilderRepo, $target.Ref) 'Yellow'
  return
}
Ok ("找到产物 {0}（{1:N0} MB，通道={2}）" -f $art.Name, ($art.Size / 1MB), $art.Kind)

if ($CheckOnly) {
  Say ''
  $same = ($i.Commit -eq $target.Sha)
  $curV = if ($i.Version -and $i.Version -ne 'unknown') { "v$($i.Version)" } else { 'unknown' }
  Say ("  当前版本：{0}    HEAD {1}" -f $curV, (SafeShort $i.Commit)) 'Cyan'
  Say ("  目标版本：{0}    SHA  {1}" -f $target.Ref, (SafeShort $target.Sha)) 'Cyan'
  Say ("  本机 HEAD {0}   目标 {1}   → {2}" -f (SafeShort $i.Commit), (SafeShort $target.Sha),
       $(if ($same) { '已对齐，直接覆盖产物即可' } else { '落后：脚本会先补源码快照再 checkout' })) 'Cyan'
  if ($same) { Ok '  结论：可以升级，覆盖 + 重签约 2 分钟，build 段 0 秒' }
  else       { Ok '  结论：可以升级，多一步源码灌对象（约 3-6 分钟）' }
  Say ''
  Say '  真正升级：重跑并选 3（覆盖 + hermes update）' 'Yellow'
  Say '  只下载并完整校验、不落地：重跑并加 -DryRun' 'Yellow'
  return
}

# 源码对象包（~120 MB）与产物并行下：原先要等产物下完、校验完才起第二轮（白等一整轮）。
$script:PrefetchJob  = $null
$script:PrefetchPack = $null
if (-not $SkipSource -and $target.Ref -match '^v') {
  $headNow = (Invoke-Native { & git -C $i.Dir rev-parse HEAD }).Text
  if ($headNow -ne $target.Sha) {
    $packDir = Join-Path $env:TEMP "hermes-src-$($target.Sha.Substring(0,12))"
    New-Item -ItemType Directory -Force -Path $packDir | Out-Null
    $script:PrefetchPack = Join-Path $packDir 'src.pack'
    $packUrl = $null
    try {
      $rel = Api-Get "repos/$BuilderRepo/releases/tags/$($target.Ref)"
      $a = @($rel.assets | Where-Object { $_.name -eq "hermes-src-$($target.Ref).pack" })[0]
      if ($a) { $packUrl = $a.browser_download_url }
    } catch { }
    if ($packUrl) {
      Say '  并行预取源码对象包...' 'DarkGray'
      $curlProxy = @(); if ($script:ProxyUrl) { $curlProxy = @('-x', $script:ProxyUrl) }
      $script:PrefetchJob = Start-Process -FilePath 'curl.exe' `
        -ArgumentList (@('-fsSL') + $curlProxy + @('--retry','3','--retry-delay','2','--retry-all-errors',
                     '--connect-timeout','20','-o',$script:PrefetchPack,$packUrl)) `
        -NoNewWindow -PassThru
    }
  }
}

$root = Get-Artifact $art
if (-not (Verify-Payload $root $target $i)) {
  Say '  产物校验不过 → 不覆盖，保持现状（下次 hermes update 会本地全量编译）' 'Yellow'
  return
}
# 版本号从产物自带的 manifest.json 读：一条 release 一份，不依赖任何滚动覆盖的文件
try {
  $m = Get-Content (Join-Path $root 'manifest.json') -Raw | ConvertFrom-Json
  if ($m.version) { Ok ("对应版本：{0}" -f $m.version) }
} catch {}

if ($DryRun) { Say ''; Say '[DryRun] 检查全部通过，未改动任何文件' 'Cyan'; return }

if (-not $Yes) {
  $go = Read-Answer '确认覆盖？(y/N)'
  if ($null -eq $go) { Show-InputClosed; return }
  if ($go -notmatch '^[Yy]') { Say '已取消' 'Yellow'; return }
}

if ($SkipSource) {
  Say '  按 -SkipSource 跳过源码快照，交给 hermes update 自己 git fetch（需要能连 GitHub）' 'Yellow'
} else {
  $srcOk = Ensure-SourceTree $i $target
  if (-not $srcOk) {
    Warn '  源码树没对齐：产物照常覆盖，随后由 hermes update 自己 fetch（需要能连 GitHub）'
  }
}

$bk = Backup-Current $i
try {
  Apply-Payload $root $i
  Ensure-ToolsNode $i $target | Out-Null   # 目标 node 就位后再重签，receipt 才绑对 node 版本
  Invoke-SignReceipts $i
  Ok '覆盖完成'
} catch {
  Warn ("覆盖失败：{0}" -f $_.Exception.Message)
  Say '  正在回滚...' 'Yellow'
  Invoke-Rollback $i
  Fail '已回滚到覆盖前状态'
}

if (-not $SkipUpdate) {
  Say ''
  # stable 渠道解析要 git ls-remote；Hermes 内部把 core.sshCommand 钉成 `ssh -o BatchMode=yes`，
  # 会丢掉全局配置里的 -i <key>，origin 是 SSH 时必然 exit 128。GIT_SSH_COMMAND 优先级更高。
  if (-not $env:GIT_SSH_COMMAND) {
    $sc = (Invoke-Native { & git config --get core.sshCommand }).Text
    if (-not $sc) {
      # 很多人只在 ~/.ssh 放了专用私钥、没写 core.sshCommand（实测本机就是这种）
      $key = Join-Path $env:USERPROFILE '.ssh\hermes-updater'
      if (Test-Path $key) {
        $sc = 'ssh -i "' + ($key -replace '\\', '/') + '"'
        Say ("  没配 core.sshCommand，改用专用密钥 {0}" -f $key) 'DarkGray'
      }
    }
    if ($sc) {
      if ($sc -notmatch 'BatchMode') { $sc = "$sc -o BatchMode=yes" }
      $env:GIT_SSH_COMMAND = $sc
      Say ("  已把 SSH 身份传给 hermes update：{0}" -f $env:GIT_SSH_COMMAND) 'DarkGray'
    } else {
      Warn '  没找到 core.sshCommand，也没找到 ~/.ssh/hermes-updater'
      Warn '  → hermes update 若报 ls-remote exit 128 就是这里；先 git config --global core.sshCommand "ssh -i <key>"'
    }
  }
  Repair-GatewayState $i
  Say '── 运行 hermes update（build 段应命中 receipt 直接跳过）────────────' 'Cyan'
  $cli = if ($i.Cli) { $i.Cli } else { 'hermes' }
  & $cli update
  if ($LASTEXITCODE -ne 0) {
    Warn ("hermes update 退出码 {0}" -f $LASTEXITCODE)
    Say ("  产物备份在 {0}；需要的话： .\hermes-update.ps1 -Rollback" -f $bk) 'Yellow'
  }
} else {
  Say ''
  Ok '已跳过 hermes update。之后手动跑：hermes update'
}
Say ''
Prune-Backups $i $KeepBackups
Say ("完成。备份目录：{0}" -f $bk) 'Cyan'
