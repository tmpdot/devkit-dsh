# ============================================================================
#  dsh-dev.ps1 — DeepSeek Harness 插件开发工具
#
#  双击同目录下的 *.cmd 快捷脚本即可使用：
#    restart-dsh.cmd      重启 dsh（= Ctrl+C + y + pnpm dsh web）
#    stop-dsh.cmd         只停止 dsh web
#    status-dsh.cmd       查看 dsh / profile 状态（只读）
#    publish.cmd          发布插件新版本（GitHub + npm）
#    update-plugins.cmd   把 profile 里的插件更新到 npm 最新版（可选镜像）
#    switch-mode.cmd      在 源代码 / npm / 本地tarball 三种形态间切换
#    pull-all.cmd         拉取所有仓库
#    plugin-manage.cmd    装卸 profile 插件
#    git-push.cmd         把插件仓库推送到 GitHub
#
#  也可以直接命令行调用：
#    powershell -NoProfile -ExecutionPolicy Bypass -File .\dsh-dev.ps1 <命令>
#
#  本脚本兼容 Windows PowerShell 5.1（双击 .cmd 走 powershell.exe）。
#  源码必须保存为 UTF-8 with BOM，否则 PS5.1 会把中文注释/输出当 ANSI 乱码。
# ============================================================================

param(
  [string]$Command = ''
)

$ErrorActionPreference = 'Stop'
try { chcp 65001 | Out-Null } catch {}
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# ---------------------------------------------------------------- 路径配置 --
# ★ 适配方式（优先级从高到低）:
#   1. 环境变量 DSH_DEV_ROOT（仓库根目录）
#   2. 环境变量 DSH_PLUGIN_REPO（插件仓库绝对路径）
#   3. 自动探测：从脚本所在目录向上查找含 deepseek-harness 的目录
#   4. 修改下方 $Root 和 $PluginRepoName 的默认值
# ★ 也可以设置 DSH_HOME 覆盖 dsh 数据目录（默认 ~/.dsh）

# -- 仓库根目录 --
$Root = if ($env:DSH_DEV_ROOT) {
  $env:DSH_DEV_ROOT
} else {
  # 自动探测：从脚本所在目录向上查找含 deepseek-harness 子目录的目录
  $probe = $PSScriptRoot
  $found = $null
  while ($probe) {
    if (Test-Path (Join-Path $probe 'deepseek-harness')) { $found = $probe; break }
    $parent = Split-Path $probe -Parent
    if ($parent -eq $probe) { break }
    $probe = $parent
  }
  if ($found) { $found } else { $HOME }
}
$Harness = Join-Path $Root 'deepseek-harness'

# -- 插件仓库 --
$PluginRepo = if ($env:DSH_PLUGIN_REPO) {
  $env:DSH_PLUGIN_REPO
} else {
  # 从脚本所在目录自动探测：找含 package.json 且 name 以 dsh- 开头的目录
  $autoPlugin = $null
  try {
    $siblings = Get-ChildItem $Root -Directory -ErrorAction SilentlyContinue
    foreach ($d in $siblings) {
      $pkgCandidate = Join-Path $d.FullName 'package.json'
      if (Test-Path $pkgCandidate) {
        try {
          $n = (Get-Content $pkgCandidate -Raw | ConvertFrom-Json).name
          if ($n -match '^dsh-' -and $n -notmatch 'deepseek-harness') { $autoPlugin = $d.FullName; break }
        } catch {}
      }
    }
  } catch {}
  if ($autoPlugin) { $autoPlugin } else { Join-Path $Root 'dsh-checkpoint-diff' }
}

# ── 额外要拉取的仓库（pull-all 用）───────────────────────
$ExtraRepos  = @()
# 示例：取消注释并改成你的仓库
# $ExtraRepos = @(
#   @{ Name = 'dsh-other-plugin'; Dir = 'dsh-other-plugin' },
# )
# ─────────────────────────────────────────────────────────
$DSHHome     = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $HOME '.dsh' }
$ProfileDir  = Join-Path $DSHHome 'profiles\web'
$ProfileJson = Join-Path $ProfileDir 'package.json'
$OfficialReg = 'https://registry.npmjs.org'
$MirrorReg   = 'https://registry.npmmirror.com'
$WebPort     = 3080

# ------------------------------------------------------------------ 基础工具 --

function Write-U8([string]$Path, [string]$Text) {
  # UTF-8 无 BOM 写入（BOM 会破坏 JSON/pnpm）
  [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Confirm([string]$Message, [bool]$Default = $true) {
  $hint = if ($Default) { 'Y/n' } else { 'y/N' }
  $r = Read-Host ("{0} [{1}]" -f $Message, $hint)
  if ([string]::IsNullOrWhiteSpace($r)) { return $Default }
  return ($r -match '^(y|yes|是)$')
}

function Select-Registry {
  Write-Host ''
  Write-Host '选择 npm 镜像源（安装依赖用）:'
  Write-Host "  [1] 官方: $OfficialReg"
  Write-Host "  [2] 淘宝/阿里镜像: $MirrorReg"
  Write-Host '  [3] 手动输入'
  $r = Read-Host '请输入 [1/2/3]，回车默认官方'
  switch ($r) {
    '2' { return $MirrorReg }
    '3' {
      $u = Read-Host 'registry 地址'
      if ([string]::IsNullOrWhiteSpace($u)) { return $OfficialReg }
      return $u.Trim()
    }
    default { return $OfficialReg }
  }
}

function Test-PortFree([int]$Port = $WebPort) {
  try {
    $c = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop
    return ($null -eq $c)
  } catch { return $true }
}

function Get-PluginName {
  # 从插件仓库的 package.json 读取插件名
  $pkgPath = Join-Path $PluginRepo 'package.json'
  if (-not (Test-Path $pkgPath)) { throw "找不到插件 package.json: $pkgPath" }
  return (Get-Content $pkgPath -Raw | ConvertFrom-Json).name
}

function Get-InstalledVersion([string]$Name) {
  $p = Join-Path $ProfileDir ("node_modules\{0}\package.json" -f $Name)
  if (Test-Path $p) {
    try { return (Get-Content $p -Raw | ConvertFrom-Json).version } catch { return '?' }
  }
  return '—'
}

function Get-LatestVersion([string]$Name, [string]$Registry = $OfficialReg) {
  $out = & npm view $Name version --registry=$Registry 2>$null
  $v = ($out | Select-Object -Last 1)
  if ($null -eq $v) { return '' }
  return ([string]$v).Trim()
}

function Read-Profile {
  if (-not (Test-Path $ProfileJson)) { throw "找不到 profile: $ProfileJson" }
  return (Get-Content $ProfileJson -Raw | ConvertFrom-Json)
}

function Set-ProfileDependency([string]$Name, [string]$Spec, [string]$JsonPath = $ProfileJson) {
  $pkg = Get-Content $JsonPath -Raw | ConvertFrom-Json
  $deps = [ordered]@{}
  if ($pkg.dependencies) {
    foreach ($prop in $pkg.dependencies.PSObject.Properties) { $deps[$prop.Name] = $prop.Value }
  }
  $deps[$Name] = $Spec
  # 保持原有顺序，只更新值
  $pkg.dependencies = $deps
  $json = $pkg | ConvertTo-Json -Depth 10
  Write-U8 $JsonPath $json
  Write-Host ("  已写入 profile: {0} = {1}" -f $Name, $Spec)
}

function Install-Profile([string]$Registry) {
  Push-Location $ProfileDir
  try {
    Write-Host ("==> pnpm install（registry: {0}）" -f $Registry)
    & pnpm install --registry=$Registry
    if ($LASTEXITCODE -ne 0) { throw 'pnpm install 失败' }
  } finally { Pop-Location }
}

function Invoke-DshPlugin([string[]]$PnpmArgs) {
  if (-not (Test-Path (Join-Path $Harness 'package.json'))) { throw "找不到 harness: $Harness" }
  Push-Location $Harness
  try {
    & pnpm dsh plugin --profile web @PnpmArgs
    if ($LASTEXITCODE -ne 0) { throw ('dsh plugin 失败: ' + ($PnpmArgs -join ' ')) }
  } finally { Pop-Location }
}

function Get-DepMode([string]$Name) {
  $pkg = Read-Profile
  $spec = $pkg.dependencies.$Name
  if ([string]::IsNullOrWhiteSpace($spec)) { return @{ Mode = 'missing'; Spec = ''; Path = '' } }
  if ($spec -like 'file:*') {
    $path = $spec.Substring(5)
    $path = $path -replace '^//', '' -replace '^/', ''
    if ($path -match '\.tgz$') { return @{ Mode = 'tarball'; Spec = $spec; Path = $path } }
    return @{ Mode = 'source'; Spec = $spec; Path = $path }
  }
  return @{ Mode = 'npm'; Spec = $spec; Path = '' }
}

function Get-ModeLabel($Mode) {
  switch ($Mode) {
    'source'  { '源代码(file: 目录)' }
    'npm'     { 'npm registry 版本' }
    'tarball' { '本地 tarball' }
    default   { '未安装' }
  }
}

function Get-NewestTarball([string]$Dir, [string]$Prefix) {
  $f = Get-ChildItem $Dir -Filter ($Prefix + '-*.tgz') -Recurse -ErrorAction SilentlyContinue |
       Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($f) { return $f.FullName }
  return $null
}

# ------------------------------------------------------------- dsh 进程控制 --

function Find-DshProcessIds {
  $ids = @()
  try {
    Get-CimInstance Win32_Process -Filter "Name='node.exe'" | ForEach-Object {
      $cl = $_.CommandLine
      if ($null -eq $cl) { return }
      $isDshCli = ($cl -match 'apps[/\\]cli[/\\]src[/\\]bin\.ts') -or
                  ($cl -match 'apps[/\\]cli[/\\]lib[/\\]bin\.js') -or
                  ($cl -match '@deepseek-ai[/\\]dsh')
      $isWeb    = ($cl -match '"web"')
      if ($isDshCli -and $isWeb) { $ids += $_.ProcessId }
    }
  } catch {
    Write-Host ("警告: 枚举进程失败: {0}" -f $_.Exception.Message)
  }
  return ,$ids
}

function Invoke-StopDsh {
  $ids = Find-DshProcessIds
  if ($ids.Count -eq 0) {
    Write-Host '没有发现正在运行的 dsh web 进程。'
    return
  }
  foreach ($id in $ids) {
    Write-Host ("结束进程树 PID {0} ..." -f $id)
    & taskkill /PID $id /T /F 2>&1 | Out-Null
  }
  # 清理残留的 pnpm dsh web 包装进程（父进程，子进程被杀后一般会自动退出）
  try {
    Get-CimInstance Win32_Process -Filter "Name='node.exe'" | ForEach-Object {
      $cl = $_.CommandLine
      if ($null -ne $cl -and $cl -match 'pnpm' -and $cl -match 'dsh' -and $cl -match 'web') {
        & taskkill /PID $_.ProcessId /T /F 2>&1 | Out-Null
      }
    }
  } catch {
    Write-Host ("警告: 清理残留进程失败: {0}" -f $_.Exception.Message)
  }
  Start-Sleep -Seconds 2
  Write-Host '已停止。'
}

function Start-DshWeb {
  if (-not (Test-Path (Join-Path $Harness 'package.json'))) {
    Write-Host ("找不到 harness 目录: {0}（可在脚本顶部修改 `$Root）" -f $Harness)
    return $false
  }
  Start-Process -FilePath $env:ComSpec -ArgumentList '/k', 'pnpm dsh web' -WorkingDirectory $Harness | Out-Null
  Write-Host "已在新的命令行窗口启动: cd /d $Harness && pnpm dsh web"
  Write-Host '（窗口保持打开；以后想停止 dsh 就在那个窗口按 Ctrl+C，提示时输入 y）'
  return $true
}

function Invoke-RestartDsh {
  Invoke-StopDsh
  for ($i = 0; $i -lt 20; $i++) {
    if (Test-PortFree) { break }
    Start-Sleep -Milliseconds 500
  }
  if (-not (Test-PortFree)) { Write-Host ("警告: 端口 {0} 仍被占用，可能没有完全退出。" -f $WebPort) }
  Start-DshWeb
}

function Show-Status {
  $ids = Find-DshProcessIds
  if ($ids.Count -gt 0) {
    Get-CimInstance Win32_Process -Filter "Name='node.exe'" | ForEach-Object {
      if ($ids -contains $_.ProcessId) {
        Write-Host ("dsh web 运行中   PID {0}   {1}" -f $_.ProcessId, $_.CommandLine)
      }
    }
  } else {
    Write-Host 'dsh web 未运行。'
  }
  if (Test-PortFree) { Write-Host "端口 $WebPort : 空闲" } else { Write-Host "端口 $WebPort : 已被监听（dsh web 在跑）" }
  Write-Host ("profile: {0}" -f $ProfileDir)
  if (Test-Path $ProfileJson) {
    $pkg = Get-Content $ProfileJson -Raw | ConvertFrom-Json
    Write-Host '  依赖（dependencies）:'
    if ($pkg.dependencies) {
      foreach ($prop in $pkg.dependencies.PSObject.Properties) {
        $iv = Get-InstalledVersion $prop.Name
        Write-Host ("    {0,-24} {1,-48} 已安装 {2}" -f $prop.Name, $prop.Value, $iv)
      }
    } else { Write-Host '    （空）' }
    if ($pkg.dsh.profile.bundles) {
      Write-Host ("  bundles 挂载顺序: {0}" -f ($pkg.dsh.profile.bundles -join ' → '))
    }
  } else {
    Write-Host ("  （找不到 {0}）" -f $ProfileJson)
  }
}

# ---------------------------------------------------------------- 发布流程 --

function Bump-Version([string]$nv) {
  Push-Location $PluginRepo
  try {
    & node -e ("const fs=require('fs');const p=JSON.parse(fs.readFileSync('package.json','utf8'));p.version='{0}';fs.writeFileSync('package.json',JSON.stringify(p,null,2)+String.fromCharCode(10))" -f $nv)
    if ($LASTEXITCODE -ne 0) { throw '更新 package.json 版本失败' }
  } finally { Pop-Location }
  Write-Host ("    package.json version → {0}" -f $nv)
}

function Stamp-Changelog([string]$nv) {
  $path = Join-Path $PluginRepo 'CHANGELOG.md'
  if (-not (Test-Path $path)) {
    Write-Host '    （没有 CHANGELOG.md，跳过）'
    return
  }
  $text = [System.IO.File]::ReadAllText($path)
  $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
  $date = Get-Date -Format 'yyyy-MM-dd'
  $mark = '## [Unreleased]'
  $idx = $text.IndexOf($mark)
  if ($idx -ge 0) {
    $text = $text.Substring(0, $idx) + "## [Unreleased]$nl$nl## [$nv] - $date" + $text.Substring($idx + $mark.Length)
  } else {
    $idx2 = $text.IndexOf('## ')
    if ($idx2 -lt 0) { $idx2 = 0 }
    $text = $text.Substring(0, $idx2) + "## [$nv] - $date$nl$nl" + $text.Substring($idx2)
  }
  Write-U8 $path $text
  Write-Host ("    CHANGELOG.md → 新 [Unreleased] + [{0}] - {1}" -f $nv, $date)
}

function Invoke-Publish {
  $pluginName = Get-PluginName
  if (-not (Test-Path (Join-Path $PluginRepo 'package.json'))) { throw "找不到插件仓库: $PluginRepo" }
  Push-Location $PluginRepo
  try {
    $cur = (Get-Content package.json -Raw | ConvertFrom-Json).version
    Write-Host ("{0} 当前版本: {1}" -f $pluginName, $cur)
    $ver = [version]$cur
    $suggest = ('{0}.{1}.{2}' -f $ver.Major, $ver.Minor, ($ver.Build + 1))
    $nv = Read-Host ("新版本号（直接回车 = 建议 {0}）" -f $suggest)
    if ([string]::IsNullOrWhiteSpace($nv)) { $nv = $suggest }
    $nv = $nv.Trim()
    if ($nv -notmatch '^\d+\.\d+\.\d+(-[a-zA-Z0-9.]+)?$') { throw "版本号格式不对: $nv（应为 x.y.z 或 x.y.z-tag）" }
    if ($nv -eq $cur) { throw '版本号没有变化，中止。' }

    # 动态获取当前分支和需要提交的产物文件
    $branch = & git rev-parse --abbrev-ref HEAD 2>$null
    if ([string]::IsNullOrWhiteSpace($branch)) { $branch = 'main' }
    $publishFiles = @('package.json', 'CHANGELOG.md')
    try {
      $pkgLocal = Get-Content 'package.json' -Raw | ConvertFrom-Json
      if ($pkgLocal.main) { $publishFiles += $pkgLocal.main }
      if ($pkgLocal.exports) {
        foreach ($prop in $pkgLocal.exports.PSObject.Properties) {
          if ($prop.Value -is [string] -and $prop.Value -notmatch '^\.') { $publishFiles += $prop.Value }
        }
      }
    } catch {
      Write-Host ("警告: 读取产物路径失败，将只提交 package.json 和 CHANGELOG.md: {0}" -f $_.Exception.Message)
    }
    $publishFiles = $publishFiles | Select-Object -Unique | Where-Object { Test-Path $_ }

    Write-Host ''
    Write-Host '发布流程预览:'
    Write-Host '  1. pnpm test（失败则中止，什么都不改）'
    Write-Host ("  2. package.json version → {0}；CHANGELOG [Unreleased] 盖章为 [{0}]" -f $nv)
    Write-Host '  3. npm publish（prepack 自动再跑测试 + 构建）'
    Write-Host ("  4. npm dist-tag add {0}@{1} dsh-plugin" -f $pluginName, $nv)
    Write-Host ("  5. web profile 依赖 → ^{0}，pnpm install（可选镜像）" -f $nv)
    Write-Host ("  6. git commit + tag v{0} + push origin {1}" -f $nv, $branch)
    Write-Host '  7. 重启 dsh'
    if (-not (Confirm '开始发布？')) { return }

    Write-Host "`n==> 1/7 pnpm test"
    & pnpm test
    if ($LASTEXITCODE -ne 0) { throw '测试失败，发布中止（还没有改任何文件）' }

    Write-Host "`n==> 2/7 更新版本号与 CHANGELOG"
    Bump-Version $nv
    Stamp-Changelog $nv

    Write-Host "`n==> 3/7 npm publish（显式指定官方源，token 在 ~/.npmrc）"
    & npm publish --registry=$OfficialReg
    if ($LASTEXITCODE -ne 0) {
      throw 'npm publish 失败（版本号和 CHANGELOG 已改；可手动改回，或修好问题后重跑本脚本）'
    }
    $confirmed = Get-LatestVersion $pluginName
    Write-Host ("    发布成功，registry 最新版 = {0}" -f $confirmed)

    Write-Host "`n==> 4/7 dist-tag: dsh-plugin"
    & npm dist-tag add ("{0}@{1}" -f $pluginName, $nv) dsh-plugin --registry=$OfficialReg
    if ($LASTEXITCODE -ne 0) {
      Write-Host ("    dist-tag 失败，稍后手动执行: npm dist-tag add {0}@{1} dsh-plugin" -f $pluginName, $nv)
    }

    Write-Host "`n==> 5/7 更新 web profile 依赖"
    if (Confirm ("把 profile 依赖改为 ^{0} 并 pnpm install？" -f $nv)) {
      Set-ProfileDependency $pluginName ('^' + $nv)
      $reg = Select-Registry
      Install-Profile $reg
    } else {
      Write-Host '    跳过。手动步骤: 编辑 ~/.dsh/profiles/web/package.json 后 pnpm install'
    }

    Write-Host "`n==> 6/7 git 提交 + tag + 推送 GitHub"
    if (Confirm '提交并推送？') {
      & git add @publishFiles
      & git commit -m ("chore: release v{0}" -f $nv)
      & git tag ("v{0}" -f $nv)
      & git push origin $branch ("v{0}" -f $nv)
      if ($LASTEXITCODE -ne 0) {
        Write-Host '    push 失败：检查网络/VPN（github.com:443）。之后手动执行:'
        Write-Host ("      git push origin {0} v{1}" -f $branch, $nv)
      }
    } else {
      $fileList = $publishFiles -join ' '
      Write-Host ("    跳过。手动步骤: git add {0}; git commit -m `"chore: release v{1}`"; git tag v{1}; git push origin {2} v{1}" -f $fileList, $nv, $branch)
    }

    Write-Host "`n==> 7/7 重启 dsh"
    if (Confirm '重启 dsh 使新版本生效？') { Invoke-RestartDsh }

    Write-Host "`n完成！v{0} 已发布。host 端改动需要重启（已提示），纯客户端改动刷新页面即可。" -f $nv
  } finally { Pop-Location }
}

# ------------------------------------------------------------ 更新插件版本 --

function Invoke-UpdatePlugins {
  $pkg = Read-Profile
  if (-not $pkg.dependencies) { Write-Host 'profile 里没有依赖。'; return }
  Write-Host '==> 查询 npm 最新版本（官方源）...'
  $rows = @()
  foreach ($prop in $pkg.dependencies.PSObject.Properties) {
    $name = $prop.Name
    $spec = $prop.Value
    # 跳过 file: 依赖（本地源码/tarball 不需要查 npm）
    if ($spec -like 'file:*') { continue }
    $rows += [pscustomobject]@{
      Name      = $name
      Installed = (Get-InstalledVersion $name)
      Latest    = (Get-LatestVersion $name)
      Spec      = $spec
    }
  }
  if ($rows.Count -eq 0) { Write-Host '没有可检查的插件（profile 依赖全是 file: 本地路径）。'; return }
  $i = 0
  foreach ($r in $rows) {
    $i++
    $flag = if ($r.Installed -ne '—' -and $r.Latest -and $r.Installed -ne $r.Latest) { ' ← 可更新' } else { '' }
    Write-Host ("  {0}. {1,-24} 已装 {2,-8} 最新 {3,-8} [{4}]{5}" -f $i, $r.Name, $r.Installed, $r.Latest, $r.Spec, $flag)
  }
  $sel = Read-Host '更新哪些？(逗号分隔序号，a=全部，直接回车=不更新)'
  if ([string]::IsNullOrWhiteSpace($sel)) { Write-Host '未选择，退出。'; return }
  $targets = @()
  if ($sel -match '^[aA]$') {
    $targets = @($rows | ForEach-Object Name)
  } else {
    foreach ($t in ($sel -split ',')) {
      $n = 0
      if ([int]::TryParse($t.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $rows.Count) {
        $targets += $rows[$n - 1].Name
      }
    }
  }
  if ($targets.Count -eq 0) { Write-Host '没有选中有效序号，退出。'; return }
  $reg = Select-Registry
  foreach ($name in $targets) {
    Write-Host ("==> 更新 {0}@latest（dsh plugin add）" -f $name)
    Invoke-DshPlugin @('add', ($name + '@latest'), ('--registry=' + $reg))
    $after = Get-InstalledVersion $name
    Write-Host ("    完成，现在安装的是: {0}" -f $after)
  }
  Write-Host ''
  Write-Host '提示: host 端改动需要重启 dsh 生效；纯客户端改动刷新页面即可。'
  if (Confirm '现在重启 dsh 吗？') { Invoke-RestartDsh }
}

# ------------------------------------------------------------ 源码/npm 切换 --

function Invoke-SwitchMode {
  $pkg = Read-Profile
  $specs = @{}
  # 动态扫描 profile 里所有依赖，对每个都提供切换选项
  foreach ($prop in $pkg.dependencies.PSObject.Properties) {
    $name = $prop.Name
    $d = Get-DepMode $name
    Write-Host ''
    Write-Host ("===== {0}（当前: {1}）=====" -f $name, (Get-ModeLabel $d.Mode))
    if ($d.Mode -ne 'missing') { Write-Host ("  当前依赖规格: {0}" -f $d.Spec) }
    Write-Host '  切换为:'
    Write-Host '    [1] 源代码模式（直接跑本地仓库源码；改完代码重启 dsh 生效）'
    Write-Host '    [2] npm registry 最新版'
    Write-Host '    [3] npm registry 指定版本（手动输入版本号）'
    # 如果这个插件就是主插件（$PluginRepo），提供 tarball 选项
    try {
      $mainName = Get-PluginName
      if ($name -eq $mainName) { Write-Host '    [4] 本地 tarball（自动选 dist 里最新打包）' }
    } catch {
      Write-Host ("    警告: 无法识别主插件: {0}" -f $_.Exception.Message)
    }
    Write-Host '    [0] 保持现状'
    $c = Read-Host '  请输入 [0-4]，直接回车 = 保持现状'
    switch ($c) {
      '1' {
        # 对主插件用 $PluginRepo，对其他插件让用户输入路径
        try {
          $mainName = Get-PluginName
          if ($name -eq $mainName) {
            $repo = $PluginRepo
          } else {
            $repo = Read-Host '  输入仓库路径（如 C:\dev\dsh-xxx）'
            if ([string]::IsNullOrWhiteSpace($repo)) { Write-Host '  未输入路径，跳过'; break }
          }
        } catch {
          $repo = $PluginRepo
        }
        if (-not (Test-Path (Join-Path $repo 'package.json'))) { Write-Host ("  找不到 {0}" -f $repo); break }
        $specs[$name] = ('file:' + $repo)
      }
      '2' {
        $lv = Get-LatestVersion $name
        if ($lv) { $specs[$name] = ('^' + $lv) } else { Write-Host '  查询最新版失败，跳过' }
      }
      '3' {
        $ver = Read-Host '  输入版本号（如 0.5.0）'
        if ($ver -match '^\d+\.\d+\.\d+$') { $specs[$name] = ($name + '@' + $ver) }
        else { Write-Host '  版本号格式不对，跳过' }
      }
      '4' {
        try {
          $mainName = Get-PluginName
          if ($name -eq $mainName) {
            $tgz = Get-NewestTarball $PluginRepo $mainName
            if ($tgz) { $specs[$name] = ('file:' + $tgz) } else { Write-Host '  dist 下没有找到 tarball' }
          } else {
            Write-Host '  tarball 仅对主插件可用，跳过'
          }
        } catch { Write-Host '  无法识别主插件，跳过' }
      }
      default { Write-Host ("  {0} 保持现状" -f $name) }
    }
  }
  if ($specs.Count -eq 0) { Write-Host '没有需要切换的插件。'; return }
  Write-Host ''
  foreach ($k in $specs.Keys) { Write-Host ("  将设置 {0} = {1}" -f $k, $specs[$k]) }
  if (-not (Confirm '确认写入 profile 并执行 pnpm install 吗？')) { return }
  foreach ($k in $specs.Keys) { Set-ProfileDependency $k $specs[$k] }
  $reg = Select-Registry
  Install-Profile $reg
  Write-Host ''
  Write-Host '提示: 源代码模式下改插件代码，host 端改动需要重启 dsh；纯客户端改动刷新页面（客户端源码改动要先 pnpm build:client）。'
  if (Confirm '现在重启 dsh 吗？') { Invoke-RestartDsh }
}

# ---------------------------------------------------------------- 拉取仓库 --

function Invoke-PullAll {
  # 始终拉取 harness + 主插件
  $repos = @(
    @{ Name = 'deepseek-harness（框架本体）'; Path = $Harness },
    @{ Name = (Split-Path $PluginRepo -Leaf) + '（主插件）'; Path = $PluginRepo }
  )
  # 加上额外仓库
  foreach ($r in $ExtraRepos) {
    $repos += @{ Name = $r.Name; Path = (Join-Path $Root $r.Dir) }
  }
  foreach ($r in $repos) {
    if (-not (Test-Path (Join-Path $r.Path '.git'))) {
      Write-Host ("跳过（不是 git 仓库）: {0}" -f $r.Path)
      continue
    }
    Write-Host ("`n===== {0}（{1}）=====" -f $r.Name, $r.Path)
    Push-Location $r.Path
    try {
      Write-Host '--- 当前状态 ---'
      & git status -sb | ForEach-Object { Write-Host ("    " + $_) }
      Write-Host '--- git pull --ff-only ---'
      & git pull --ff-only
      if ($LASTEXITCODE -ne 0) {
        Write-Host '    （拉取失败：可能有本地未推送提交或冲突，需要手动处理）'
      }
    } finally { Pop-Location }
  }
  Write-Host ''
  Write-Host ("提示: 如果 deepseek-harness 有更新，之后执行: cd /d {0} && pnpm install" -f $Harness)
  Write-Host '插件/harness 更新后用 restart-dsh.cmd 重启生效。'
}

# ------------------------------------------------------------ 装卸插件菜单 --

function Invoke-PluginManage {
  Write-Host '装卸 profile 插件（等价于 pnpm dsh plugin --profile web ...）'
  Write-Host '  [1] 安装/更新插件'
  Write-Host '  [2] 卸载插件'
  Write-Host '  [3] 查看已安装'
  $c = Read-Host '请输入 [1-3]'
  switch ($c) {
    '1' {
      $spec = Read-Host '包名@版本（如 dsh-xxx@latest；直接回车则下一步输入包名）'
      if ([string]::IsNullOrWhiteSpace($spec)) {
        $spec = Read-Host '包名'
      }
      if ([string]::IsNullOrWhiteSpace($spec)) { return }
      if ($spec -notmatch '@') { $spec = $spec + '@latest' }
      $reg = Select-Registry
      Invoke-DshPlugin @('add', $spec, ('--registry=' + $reg))
      Write-Host '新插件装完后需要重启 dsh 才会挂载。'
      if (Confirm '现在重启 dsh 吗？') { Invoke-RestartDsh }
    }
    '2' {
      $pkg = Read-Profile
      $names = @($pkg.dependencies.PSObject.Properties.Name)
      if ($names.Count -eq 0) { Write-Host 'profile 里没有依赖。'; return }
      for ($i = 0; $i -lt $names.Count; $i++) {
        Write-Host ("  {0}. {1}" -f ($i + 1), $names[$i])
      }
      $sel = Read-Host '选择要卸载的序号'
      $n = 0
      if (-not [int]::TryParse($sel, [ref]$n) -or $n -lt 1 -or $n -gt $names.Count) {
        Write-Host '序号无效。'; return
      }
      $name = $names[$n - 1]
      if (-not (Confirm ("确认卸载 {0}？" -f $name))) { return }
      Invoke-DshPlugin @('remove', $name)
      Write-Host '卸载完成，需要重启 dsh 生效。'
    }
    '3' { Show-Status }
    default { Write-Host '无效选择。' }
  }
}

# ---------------------------------------------------------------- 推送 GitHub --

function Invoke-PushPlugin {
  if (-not (Test-Path (Join-Path $PluginRepo '.git'))) { throw "找不到插件仓库: $PluginRepo" }
  Push-Location $PluginRepo
  try {
    & git status -sb
    $staged = & git status --porcelain
    if ([string]::IsNullOrWhiteSpace($staged)) { Write-Host '工作区干净，没有可推送的内容。'; return }
    $pushBranch = & git rev-parse --abbrev-ref HEAD 2>$null
    if ([string]::IsNullOrWhiteSpace($pushBranch)) { $pushBranch = 'main' }
    if (-not (Confirm ("推送到 GitHub (origin {0}) 吗？" -f $pushBranch))) { return }
    & git push origin $pushBranch
    if ($LASTEXITCODE -ne 0) { Write-Host 'push 失败：检查网络/VPN（github.com:443）。' }
  } finally { Pop-Location }
}

# ------------------------------------------------------------------ 分发入口 --

function Show-Usage {
  Write-Host @'
dsh-dev.ps1 — DeepSeek Harness 插件开发工具

用法: powershell -NoProfile -ExecutionPolicy Bypass -File .\dsh-dev.ps1 <命令>
（平时直接双击同目录下的 *.cmd 快捷脚本即可）

命令:
  status   查看 dsh web / profile 状态（只读）
  restart  停止正在运行的 dsh web 并重新启动
  stop     只停止 dsh web
  publish  发布插件新版本（测试→改版本→npm publish→更新profile→git tag/push→dist-tag）
  update   检查并更新 profile 里插件到 npm 最新版（可选镜像）
  switch   在 源代码 / npm / 本地tarball 三种形态间切换插件
  pull     拉取所有仓库
  plugin   装卸 profile 插件（菜单式）
  push     把插件仓库推送到 GitHub
'@
}

if ($MyInvocation.InvocationName -ne '.') {
  if ([string]::IsNullOrWhiteSpace($Command)) { Show-Usage; exit 0 }
  switch ($Command.ToLower()) {
    'status'  { Show-Status }
    'restart' { Invoke-RestartDsh }
    'stop'    { Invoke-StopDsh }
    'publish' { Invoke-Publish }
    'update'  { Invoke-UpdatePlugins }
    'switch'  { Invoke-SwitchMode }
    'pull'    { Invoke-PullAll }
    'plugin'  { Invoke-PluginManage }
    'push'    { Invoke-PushPlugin }
    default   { Write-Host ("未知命令: {0}" -f $Command); Show-Usage; exit 1 }
  }
}
