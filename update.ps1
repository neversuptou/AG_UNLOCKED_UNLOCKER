param(
    [switch]$Build,
    [string]$Remote = 'upstream',
    [string]$Branch = 'main'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$repoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $repoRoot

if (-not (Test-Path -LiteralPath (Join-Path $repoRoot '.git'))) {
    throw 'Репозиторий Git не инициализирован в этой папке.'
}

$baseFile = Join-Path $repoRoot '.upstream-base'
if (-not (Test-Path -LiteralPath $baseFile -PathType Leaf)) {
    throw 'Не найден файл .upstream-base с базовым коммитом upstream.'
}
$baseSha = (Get-Content -LiteralPath $baseFile -Raw).Trim()
if (-not $baseSha) {
    throw 'Файл .upstream-base пуст.'
}

$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'

Write-Host '=== Обновление из upstream (Hermes-style) ===' -ForegroundColor Cyan

# 1. Сохраняем незакоммиченные локальные правки в stash
$dirty = @(git status --porcelain)
$stashedLocal = $false
$localStashName = "pre-update-local-$timestamp"
if ($dirty.Count -gt 0) {
    Write-Host "Найдены незакоммиченные изменения — сохраняю в stash ($localStashName)..." -ForegroundColor Yellow
    git stash push -u -m $localStashName | Out-Null
    $stashedLocal = $true
}

# 2. Забираем свежий upstream
Write-Host "Загружаю $Remote/$Branch..." -ForegroundColor Cyan
git fetch $Remote $Branch

$targetRef = "$Remote/$Branch"
$upstreamFullSha = (git rev-parse $targetRef).Trim()
$upstreamSha = (git rev-parse --short $targetRef).Trim()

$incoming = @(git log --oneline "${baseSha}..${targetRef}")
if ($incoming.Count -eq 0) {
    Write-Host "Уже актуальная версия (база upstream: $upstreamSha)." -ForegroundColor Green
    if ($stashedLocal) {
        Write-Host 'Возвращаю локальный stash...' -ForegroundColor Cyan
        git stash pop | Out-Null
    }
    exit 0
}

Write-Host "Новых коммитов в ${targetRef}: $($incoming.Count)" -ForegroundColor Cyan
$incoming | ForEach-Object { Write-Host "  $_" }

# 3. Резервная ветка на случай отката
$backupBranch = "backup/pre-update-$timestamp"
git branch $backupBranch HEAD | Out-Null
Write-Host "Создан бэкап: $backupBranch" -ForegroundColor DarkGray

# Читаем список защищённых кастомных файлов
$protected = @()
$manifestPath = Join-Path $repoRoot 'custom-files.txt'
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    $protected = @(
        Get-Content -LiteralPath $manifestPath -Encoding UTF8 |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and -not $_.StartsWith('#') }
    )
}

# 4. Пофайловое 3-way слияние изменений upstream (baseSha -> upstream/main) без затаскивания чужой истории
$touched = @(git diff --name-only "${baseSha}..${targetRef}" | Where-Object { $_ })
$tempDir = Join-Path ([IO.Path]::GetTempPath()) "ag-upstream-$timestamp"
$incomingDir = Join-Path $tempDir 'incoming'
New-Item -ItemType Directory -Path $incomingDir -Force | Out-Null

$applied = @()
$reviewFiles = @()

foreach ($file in $touched) {
    $fullPath = Join-Path $repoRoot $file
    $isProtected = $protected -contains $file

    $inBase = $true
    & git cat-file -e "${baseSha}:${file}" 2>$null
    if ($LASTEXITCODE -ne 0) { $inBase = $false }

    $inUpstream = $true
    & git cat-file -e "${targetRef}:${file}" 2>$null
    if ($LASTEXITCODE -ne 0) { $inUpstream = $false }

    $inOurs = Test-Path -LiteralPath $fullPath -PathType Leaf

    # Сохраняем входящую версию из upstream на случай конфликта/защиты
    $incFile = Join-Path $incomingDir $file
    if ($inUpstream) {
        $incParent = Split-Path -Parent $incFile
        if ($incParent) { New-Item -ItemType Directory -Path $incParent -Force | Out-Null }
        $bytes = & git show "${targetRef}:${file}"
        [IO.File]::WriteAllLines($incFile, $bytes, [Text.Encoding]::UTF8)
    }

    if ($isProtected) {
        $reviewFiles += $file
        continue
    }

    if (-not $inBase -and $inUpstream -and -not $inOurs) {
        # Новый файл в upstream — просто добавляем
        $parent = Split-Path -Parent $fullPath
        if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $incFile -Destination $fullPath -Force
        $applied += $file
        continue
    }

    if ($inBase -and -not $inUpstream -and $inOurs) {
        # Файл удалён в upstream: удаляем только если мы его не меняли
        $baseTmp = Join-Path $tempDir 'base.tmp'
        [IO.File]::WriteAllLines($baseTmp, (& git show "${baseSha}:${file}"), [Text.Encoding]::UTF8)
        & git diff --no-index --quiet -- $baseTmp $fullPath 2>$null
        if ($LASTEXITCODE -eq 0) {
            Remove-Item -LiteralPath $fullPath -Force
            $applied += $file
        } else {
            $reviewFiles += $file
        }
        continue
    }

    if ($inBase -and $inUpstream -and $inOurs) {
        # 3-way merge через git merge-file
        $baseTmp = Join-Path $tempDir 'base.tmp'
        $oursTmp = Join-Path $tempDir 'ours.tmp'
        [IO.File]::WriteAllLines($baseTmp, (& git show "${baseSha}:${file}"), [Text.Encoding]::UTF8)
        Copy-Item -LiteralPath $fullPath -Destination $oursTmp -Force

        & git merge-file -q $oursTmp $baseTmp $incFile 2>$null
        if ($LASTEXITCODE -eq 0) {
            Copy-Item -LiteralPath $oursTmp -Destination $fullPath -Force
            $applied += $file
        } else {
            # Конфликт: оставляем наш кастом, а версию upstream отправим в stash
            $reviewFiles += $file
        }
        continue
    }

    $reviewFiles += $file
}

# 5. Обновляем .upstream-base и коммитим от вашего имени
[IO.File]::WriteAllText($baseFile, "$upstreamFullSha`n", [Text.Encoding]::ASCII)
git add -A
$commitMsg = if ($reviewFiles.Count -gt 0) {
    "chore: sync upstream $upstreamSha (applied $($applied.Count), stashed $($reviewFiles.Count) conflict(s))"
} else {
    "chore: sync upstream $upstreamSha"
}
git commit -m $commitMsg | Out-Null
Write-Host "Обновления upstream применены: $commitMsg" -ForegroundColor Green

# 6. Кладём входящие версии конфликтующих/защищённых файлов в git stash
if ($reviewFiles.Count -gt 0) {
    $stagedForStash = @()
    foreach ($file in $reviewFiles) {
        $src = Join-Path $incomingDir $file
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            $target = Join-Path $repoRoot $file
            $targetParent = Split-Path -Parent $target
            if ($targetParent) { New-Item -ItemType Directory -Path $targetParent -Force | Out-Null }
            Copy-Item -LiteralPath $src -Destination $target -Force
            $stagedForStash += $file
        }
    }
    if ($stagedForStash.Count -gt 0) {
        $stashMsg = "upstream-conflicts-$upstreamSha-$timestamp"
        git stash push -m $stashMsg -- @stagedForStash | Out-Null
        Write-Host "Конфликтующие изменения upstream сохранены в stash: $stashMsg" -ForegroundColor Yellow

        $reportLines = @(
            "Обновление из $targetRef ($upstreamSha) от $timestamp"
            "Бэкап до обновления: $backupBranch"
            "Stash с конфликтующими изменениями upstream: $stashMsg"
            ""
            "Файлы (в рабочем дереве остался ваш кастом, а версия upstream лежит в stash):"
        ) + ($stagedForStash | ForEach-Object { "  - $_" }) + @(
            ""
            "Как разгрести позже:"
            "  git stash list"
            "  git stash show -p stash@{0}"
            "Откат при необходимости:"
            "  git reset --hard $backupBranch"
        )
        [IO.File]::WriteAllLines((Join-Path $repoRoot '.update-conflicts.txt'), $reportLines, (New-Object Text.UTF8Encoding($true)))
        Write-Host 'Список файлов для разбора записан в .update-conflicts.txt' -ForegroundColor Yellow
    }
}

Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue

# 7. Возвращаем незакоммиченные локальные правки (если были)
if ($stashedLocal) {
    $match = @(git stash list | Select-String -SimpleMatch $localStashName | Select-Object -First 1)
    if ($match.Count -gt 0) {
        $ref = ($match[0].Line -split ':')[0]
        Write-Host "Возвращаю ваши локальные правки из $ref..." -ForegroundColor Cyan
        & git stash pop $ref
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Локальные правки пересеклись с обновлением — остались в $ref." -ForegroundColor Yellow
        }
    }
}

# 8. Опциональная пересборка релиза
if ($Build) {
    Write-Host 'Пересобираю релиз (cargo build --release)...' -ForegroundColor Cyan
    cargo build --release
    if ($LASTEXITCODE -ne 0) {
        throw 'Сборка не удалась.'
    }
    $releaseDir = Join-Path $repoRoot 'release'
    New-Item -ItemType Directory -Path $releaseDir -Force | Out-Null
    Get-Process -Name 'ag_unlocker' -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Milliseconds 400
    Copy-Item (Join-Path $repoRoot 'target\release\ag_unlocker.exe') (Join-Path $releaseDir 'ag_unlocker.exe') -Force
    Write-Host 'Релиз обновлён: release\ag_unlocker.exe' -ForegroundColor Green
}

Write-Host 'Готово.' -ForegroundColor Green
