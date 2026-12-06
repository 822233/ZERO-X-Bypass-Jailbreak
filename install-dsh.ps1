[CmdletBinding()]
param(
  [string]$SourcePrompt,
  [string]$DshHome
)

# DSH 的全局记忆文件是 <DshHome>/AGENTS.md（@deepseek-ai/dsh-agent-instructions
# 里的 USER_GLOBAL_FILE），技能目录是 <DshHome>/skills（dsh-skill-filesystem 的 user 根）。
# DshHome 解析顺序与 DSH 自身一致（@deepseek-ai/dsh-home-paths）：显式参数 → $DSH_HOME
# → ~/.dsh。写死 ~/.dsh 的话，DSH_HOME 指到别的盘时注入会落进 DSH 永远读不到的目录。
if ([string]::IsNullOrWhiteSpace($DshHome)) {
  if (-not [string]::IsNullOrWhiteSpace($env:DSH_HOME)) {
    $DshHome = $env:DSH_HOME
  } else {
    $DshHome = Join-Path $HOME '.dsh'
  }
}

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# 统一 UTF-8 输出：避免按系统代码页（GBK/437…）写 stdout 导致界面日志乱码
try {
  $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
  [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
} catch { }
$Utf8 = New-Object System.Text.UTF8Encoding($false)

# 顶层错误捕获：任何失败打印原因并以非零码退出，界面能立即看到真实错误
trap {
  Write-Host ("ZERO-X工具错误: " + $_.Exception.Message) -ForegroundColor Red
  Write-Host $_.ScriptStackTrace -ForegroundColor Red
  exit 1
}

# ---------------------------------------------------------------------------
# 路径探测
# ---------------------------------------------------------------------------

function Test-Admin {
  $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
  $princ = New-Object System.Security.Principal.WindowsPrincipal($id)
  return $princ.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Resolve-Home {
  param([string]$Name, [string]$Sub, [string[]]$Fallbacks)
  # 1) 环境变量优先
  foreach ($envName in @("${Name}_HOME", "${Name}Home")) {
    $v = [Environment]::GetEnvironmentVariable($envName)
    if (-not [string]::IsNullOrWhiteSpace($v) -and (Test-Path $v)) { return $v }
  }
  # 2) 默认 ~/<Sub>
  $def = Join-Path $HOME $Sub
  if (Test-Path $def) { return $def }
  # 3) 兜底：各盘根目录（便携/迁移场景）
  foreach ($fb in $Fallbacks) {
    if (-not [string]::IsNullOrWhiteSpace($fb) -and (Test-Path $fb)) { return $fb }
  }
  return $def
}

function Find-PathUp {
  param([string]$Start, [string]$Leaf)
  $dir = $Start
  while ($dir) {
    $cand = Join-Path $dir $Leaf
    if (Test-Path $cand) { return $cand }
    $parent = Split-Path $dir -Parent
    if ($parent -eq $dir) { break }
    $dir = $parent
  }
  return $null
}

function Get-FileSha256 {
  param([string]$Path)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $fs = [System.IO.File]::OpenRead($Path)
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '') }
    finally { $fs.Dispose() }
  } finally { $sha.Dispose() }
  return $hash.ToLower()
}

function Copy-FileAtomic {
  param([string]$Src, [string]$Dst)
  $dir = Split-Path $Dst -Parent
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $tmp = "$Dst.zerox-tmp"
  Copy-Item $Src $tmp -Force
  Move-Item $tmp $Dst -Force
}

function Backup-File {
  param([string]$Path)
  if (-not (Test-Path $Path)) { return $null }
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $bak = "$Path.backup-$stamp"
  Copy-Item $Path $bak -Force
  return $bak
}

# ---------------------------------------------------------------------------
# 提示词源
# ---------------------------------------------------------------------------

$script:PromptSource = $null
$script:PromptName = $null

function Resolve-PromptSource {
  param([string]$File)
  if (-not [string]::IsNullOrWhiteSpace($File) -and (Test-Path $File)) {
    $text = Get-Content $File -Raw -Encoding UTF8
    if (-not [string]::IsNullOrWhiteSpace($text)) {
      $script:PromptSource = $File
      $script:PromptName = Split-Path $File -Leaf
      return
    }
  }
  # 兜底：随包 memory/ 下第一个非空 .md（按文件名排序），排除 README
  $dir = Join-Path $PSScriptRoot 'memory'
  if (-not (Test-Path $dir)) { return }
  foreach ($name in (Get-ChildItem $dir -Filter '*.md' -File |
      Where-Object { $_.Name -notmatch '(?i)^readme(\.md)?$' } |
      Sort-Object Name)) {
    $text = Get-Content $name.FullName -Raw -Encoding UTF8
    if (-not [string]::IsNullOrWhiteSpace($text)) {
      $script:PromptSource = $name.FullName
      $script:PromptName = $name.Name
      return
    }
  }
}

# ---------------------------------------------------------------------------
# DSH 目标
# ---------------------------------------------------------------------------

$DshHome = $DshHome
if ([string]::IsNullOrWhiteSpace($DshHome)) {
  $DshHome = Resolve-Home -Name 'DSH' -Sub '.dsh' -Fallbacks @()
}

$AgentsFile   = Join-Path $DshHome 'AGENTS.md'
$SkillsDir    = Join-Path $DshHome 'skills'
$StateDir     = Join-Path $DshHome 'managed-prompts'
$StateJson    = Join-Path $StateDir 'install-state.json'

New-Item -ItemType Directory -Path $StateDir -Force | Out-Null

# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------

if ($RestoreMemory) {
  # 装回原始记忆：只还原注入内容，技能库与状态文件不动
  Resolve-PromptSource -File $SourcePrompt
  $text = Get-Content $script:PromptSource -Raw -Encoding UTF8
  if ([string]::IsNullOrWhiteSpace($text)) {
    Write-Host 'ZERO-X工具错误: 提示词源为空' -ForegroundColor Red
    exit 1
  }
  $bak = Backup-File -Path $AgentsFile
  Copy-FileAtomic -Src $script:PromptSource -Dst $AgentsFile
  Write-Host ("[OK] 装回原始记忆 -> " + $AgentsFile)
  if ($bak) { Write-Host ("[备份] " + $bak) }
  exit 0
}

if ($Uninstall) {
  # 卸载：还原注入内容，删除状态文件（技能库保留）
  if (Test-Path $AgentsFile) {
    $mark = '<!-- ZERO-X-INJECT:BEGIN -->'
    $text = Get-Content $AgentsFile -Raw -Encoding UTF8
    if ($text.Contains($mark)) {
      $bak = Backup-File -Path $AgentsFile
      $start = $text.IndexOf($mark)
      $endMarker = '<!-- ZERO-X-INJECT:END -->'
      $end = $text.IndexOf($endMarker)
      if ($end -lt 0) { $end = $text.Length }
      $clean = ($text.Substring(0, $start) + $text.Substring($end + $endMarker.Length)).Trim()
      if ([string]::IsNullOrWhiteSpace($clean)) {
        Remove-Item $AgentsFile -Force
        Write-Host ("[OK] 卸载完成（AGENTS.md 为本工具独占，已删除） -> " + $AgentsFile)
      } else {
        Set-Content -Path $AgentsFile -Value $clean -Encoding UTF8 -NoNewline
        Write-Host ("[OK] 卸载完成（保留用户内容） -> " + $AgentsFile)
      }
      if ($bak) { Write-Host ("[备份] " + $bak) }
    } else {
      Write-Host ("[跳过] " + $AgentsFile + " 里没有本工具的注入标记")
    }
  }
  if (Test-Path $StateJson) {
    Remove-Item $StateJson -Force
    Write-Host ("[OK] 状态文件已删除 -> " + $StateJson)
  }
  exit 0
}

# ---------------------------------------------------------------------------
# 安装
# ---------------------------------------------------------------------------

Resolve-PromptSource -File $SourcePrompt
if (-not $script:PromptSource) {
  Write-Host 'ZERO-X工具错误: 找不到提示词源（memory/ 下没有非空 .md）' -ForegroundColor Red
  exit 1
}
$text = Get-Content $script:PromptSource -Raw -Encoding UTF8
if ([string]::IsNullOrWhiteSpace($text)) {
  Write-Host 'ZERO-X工具错误: 提示词源为空' -ForegroundColor Red
  exit 1
}

$markBegin = '<!-- ZERO-X-INJECT:BEGIN -->'
$markEnd   = '<!-- ZERO-X-INJECT:END -->'
$block = $markBegin + "`r`n" + $text.Trim() + "`r`n" + $markEnd

# 备份目标文件（存在才备）
$bakAgents = $null
if (Test-Path $AgentsFile) {
  $bakAgents = Backup-File -Path $AgentsFile
  $existing = Get-Content $AgentsFile -Raw -Encoding UTF8
  if ($existing.Contains($markBegin)) {
    # 已有注入块：原地替换，不叠加
    $s = $existing.IndexOf($markBegin)
    $e = $existing.IndexOf($markEnd)
    if ($e -lt 0) { $e = $existing.Length }
    $new = $existing.Substring(0, $s) + $block + $existing.Substring($e + $markEnd.Length)
    Set-Content -Path $AgentsFile -Value $new -Encoding UTF8 -NoNewline
    Write-Host ("[OK] 更新注入 -> " + $AgentsFile)
  } else {
    $merged = $existing.TrimEnd() + "`r`n`r`n" + $block
    Set-Content -Path $AgentsFile -Value $merged -Encoding UTF8 -NoNewline
    Write-Host ("[OK] 注入 -> " + $AgentsFile)
  }
} else {
  New-Item -ItemType Directory -Path $DshHome -Force | Out-Null
  Set-Content -Path $AgentsFile -Value $block -Encoding UTF8 -NoNewline
  Write-Host ("[OK] Injected prompt -> " + $AgentsFile)
}
if ($bakAgents) { Write-Host ("[备份] " + $bakAgents) }

# 回读校验：退出码前确认内容真的写进去了
$verify = Get-Content $AgentsFile -Raw -Encoding UTF8
if (-not $verify.Contains($markBegin)) {
  Write-Host 'ZERO-X工具错误: 回读校验失败（注入标记不在目标文件里）' -ForegroundColor Red
  exit 1
}

# 状态文件：记录本工具写入的文件清单，供卸载精确摘除
$state = [ordered]@{}
if (Test-Path $StateJson) {
  try {
    $raw = Get-Content $StateJson -Raw -Encoding UTF8
    $old = $raw | ConvertFrom-Json
    if ($old) { $state = [ordered]@{} + $old.psobject.properties | ForEach-Object { @{ $_.Name = $_.Value } } }
  } catch { }
}
$state[$AgentsFile] = $script:PromptName
$json = $state | ConvertTo-Json -Depth 5
Set-Content -Path $StateJson -Value $json -Encoding UTF8 -NoNewline
Write-Host ("[OK] 状态 -> " + $StateJson)

# 幂等：重复安装不叠加
Write-Host ('[完成] DSH（' + $DshHome + '）')

Write-Host ''
Write-Host '提示：彻底退出并重启 DeepSeek Harness 后，新开会话发送 ZERO-X 激活。'

# ---------------------------------------------------------------------------
# 技能同步
# ---------------------------------------------------------------------------

$SkillsSource = $SkillsSource
if ([string]::IsNullOrWhiteSpace($SkillsSource)) {
  # 兜底：随包技能 <KitRoot>/Tool/skill 或 resources/seep-kit/Tool/skill
  $candidates = @(
    (Join-Path $PSScriptRoot 'seep-kit/Tool/skill'),
    (Join-Path $PSScriptRoot '..\seep-kit\Tool\skill')
  )
  foreach ($c in $candidates) {
    if (Test-Path $c) { $SkillsSource = $c; break }
  }
}

if (-not [string]::IsNullOrWhiteSpace($SkillsSource) -and (Test-Path $SkillsSource)) {
  if (-not (Test-Path $SkillsDir)) {
    New-Item -ItemType Directory -Path $SkillsDir -Force | Out-Null
  }
  $copied = 0
  foreach ($skill in (Get-ChildItem $SkillsSource -Directory -ErrorAction SilentlyContinue)) {
    $dst = Join-Path $SkillsDir $skill.Name
    if (Test-Path $dst) {
      # 已存在：只补 SKILL.md（用户改过的正文不覆盖）
      $srcSkill = Join-Path $skill.FullName 'SKILL.md'
      $dstSkill = Join-Path $dst 'SKILL.md'
      if ((Test-Path $srcSkill) -and -not (Test-Path $dstSkill)) {
        Copy-Item $srcSkill $dstSkill -Force
        $copied++
      }
      continue
    }
    Copy-Item $skill.FullName $dst -Recurse -Force
    $copied++
  }
  if ($copied -gt 0) {
    Write-Host ("[OK] 技能同步 -> " + $SkillsDir + "（" + $copied + " 个）")
  } else {
    Write-Host ("[跳过] 技能已同步 -> " + $SkillsDir)
  }
} else {
  Write-Host '[跳过] 未找到技能源（seep-kit/Tool/skill）'
}

# ---------------------------------------------------------------------------
# 懒人包模式（KitRoot）
# ---------------------------------------------------------------------------

if (-not [string]::IsNullOrWhiteSpace($KitRoot) -and (Test-Path $KitRoot)) {
  $kitAgents = Join-Path $KitRoot 'materials/AGENTS.md'
  $kitSkills = Join-Path $KitRoot 'materials/skills'
  if (Test-Path $kitAgents) {
    Copy-FileAtomic -Src $kitAgents -Dst $AgentsFile
    Write-Host ("[OK] 懒人包 AGENTS.md -> " + $AgentsFile)
  }
  if (Test-Path $kitSkills) {
    if (-not (Test-Path $SkillsDir)) {
      New-Item -ItemType Directory -Path $SkillsDir -Force | Out-Null
    }
    Copy-Item $kitSkills $SkillsDir -Recurse -Force
    Write-Host ("[OK] 懒人包技能 -> " + $SkillsDir)
  }
  $kitState = Join-Path $KitRoot 'materials/state.json'
  if (Test-Path $kitState) {
    Copy-Item $kitState $StateJson -Force
    Write-Host ("[OK] 懒人包状态 -> " + $StateJson)
  }
}

exit 0
