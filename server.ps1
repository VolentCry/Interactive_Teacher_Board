$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Web.Extensions

$RootDir = $PSScriptRoot
$BoardsDir = Join-Path $RootDir "boards"
$AssetsDir = Join-Path $BoardsDir "assets"
$BackupsDir = Join-Path $BoardsDir "backups"
$IndexFile = Join-Path $BoardsDir ".index.json"
$BoardHtmlPath = Join-Path $RootDir "board.html"
$PreferredPort = 8765
$PortFile = Join-Path ([System.IO.Path]::GetTempPath()) "interactive_desk_port.txt"
$MaxBackupsPerBoard = 10
$BackupIntervalSec = 120
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$LastBackupTime = @{}

foreach ($dir in @($BoardsDir, $AssetsDir, $BackupsDir)) {
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir | Out-Null
    }
}

function New-JsonSerializer {
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = 134217728
    return $js
}

function Sanitize-FileName([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { $name = "Без названия" }
    $clean = $name.Trim() -replace '[\\/:*?"<>|]', '_'
    $clean = $clean.TrimEnd('.', ' ')
    if ([string]::IsNullOrWhiteSpace($clean)) { $clean = "Без названия" }
    if ($clean.Length -gt 80) { $clean = $clean.Substring(0, 80).TrimEnd('.', ' ') }
    return $clean
}

function Sanitize-BoardId([string]$id) {
    if ([string]::IsNullOrWhiteSpace($id)) { return "board" }
    $clean = $id -replace '[^a-zA-Z0-9_-]', '_'
    if ([string]::IsNullOrWhiteSpace($clean)) { return "board" }
    if ($clean.Length -gt 64) { $clean = $clean.Substring(0, 64) }
    return $clean
}

function Write-BytesAtomic([string]$targetPath, [byte[]]$bytes) {
    $dir = [System.IO.Path]::GetDirectoryName($targetPath)
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir | Out-Null
    }
    $tmpPath = "$targetPath.tmp.$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        [System.IO.File]::WriteAllBytes($tmpPath, $bytes)
        if (Test-Path $targetPath) {
            try {
                [System.IO.File]::Replace($tmpPath, $targetPath, $null)
            } catch {
                Move-Item -Path $tmpPath -Destination $targetPath -Force
            }
        } else {
            Move-Item -Path $tmpPath -Destination $targetPath -Force
        }
    } catch {
        if (Test-Path $tmpPath) {
            Remove-Item -Path $tmpPath -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Write-TextAtomic([string]$targetPath, [string]$text) {
    $bytes = $utf8NoBom.GetBytes($text)
    Write-BytesAtomic $targetPath $bytes
}

function Get-Sha256HexPrefix([byte[]]$bytes, [int]$hexLen = 32) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($bytes)
        $sb = New-Object System.Text.StringBuilder($hash.Length * 2)
        foreach ($b in $hash) {
            [void]$sb.Append($b.ToString("x2"))
        }
        $hex = $sb.ToString()
        if ($hexLen -gt 0 -and $hexLen -lt $hex.Length) {
            return $hex.Substring(0, $hexLen)
        }
        return $hex
    } finally {
        $sha.Dispose()
    }
}

function Get-ExtFromMime([string]$mime) {
    if ([string]::IsNullOrWhiteSpace($mime)) { return "png" }
    $m = $mime.ToLowerInvariant().Split(';')[0].Trim()
    switch ($m) {
        "image/jpeg" { return "jpg" }
        "image/jpg"  { return "jpg" }
        "image/png"  { return "png" }
        "image/webp" { return "webp" }
        "image/gif"  { return "gif" }
        "image/svg+xml" { return "svg" }
        "image/bmp"  { return "bmp" }
        default      { return "png" }
    }
}

function Get-MimeFromExt([string]$ext) {
    switch ($ext.ToLowerInvariant().TrimStart('.')) {
        "jpg"  { return "image/jpeg" }
        "jpeg" { return "image/jpeg" }
        "png"  { return "image/png" }
        "webp" { return "image/webp" }
        "gif"  { return "image/gif" }
        "svg"  { return "image/svg+xml" }
        "bmp"  { return "image/bmp" }
        default { return "application/octet-stream" }
    }
}

function Save-AssetBytes([byte[]]$bytes, [string]$ext) {
    if ($null -eq $bytes -or $bytes.Length -eq 0) {
        throw "Empty asset data"
    }
    $cleanExt = ($ext.ToLowerInvariant().TrimStart('.') -replace '[^a-z0-9]', '')
    if (-not @("png", "jpg", "jpeg", "webp", "gif", "bmp", "svg").Contains($cleanExt)) {
        $cleanExt = "png"
    }
    if ($cleanExt -eq "jpeg") { $cleanExt = "jpg" }

    $hash = Get-Sha256HexPrefix $bytes 32
    $fileName = "$hash.$cleanExt"
    $targetPath = Join-Path $AssetsDir $fileName
    $deduplicated = $false
    if (Test-Path $targetPath) {
        $deduplicated = $true
    } else {
        Write-BytesAtomic $targetPath $bytes
    }
    return @{
        fileName = $fileName
        url = "/api/asset/$fileName"
        size = $bytes.Length
        deduplicated = $deduplicated
    }
}

function Extract-DataUrlsFromBoardObject($obj) {
    $extracted = 0
    if ($null -eq $obj -or -not $obj.ContainsKey("ops") -or $null -eq $obj["ops"]) {
        return 0
    }
    foreach ($op in $obj["ops"]) {
        if ($null -eq $op) { continue }
        if ($op -is [System.Collections.IDictionary] -and $op["type"] -eq "image" -and $op.ContainsKey("src")) {
            $src = [string]$op["src"]
            if ($src -match '^data:(image/[a-zA-Z0-9+.-]+);base64,(.+)$') {
                $mime = $Matches[1]
                $b64 = $Matches[2]
                try {
                    $imgBytes = [Convert]::FromBase64String($b64)
                    $ext = Get-ExtFromMime $mime
                    $saved = Save-AssetBytes $imgBytes $ext
                    $op["src"] = $saved.url
                    $extracted++
                } catch {
                    # Leave original data URL if malformed
                }
            }
        }
    }
    return $extracted
}

# =============================================================================
# Lightweight Sidecar Index (boards/.index.json)
# Avoids re-parsing multi-MB board files on every list/save/rename/delete.
# =============================================================================
$BoardIndex = @{}

function Load-BoardIndex {
    $script:BoardIndex = @{}
    if (-not (Test-Path $IndexFile)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($IndexFile, [System.Text.Encoding]::UTF8)
        $js = New-JsonSerializer
        $parsed = $js.DeserializeObject($raw)
        if ($parsed -is [System.Collections.IDictionary]) {
            foreach ($k in $parsed.Keys) {
                $entry = $parsed[$k]
                if ($entry -is [System.Collections.IDictionary]) {
                    $script:BoardIndex[[string]$k] = @{
                        id = [string]$entry["id"]
                        name = [string]$entry["name"]
                        fileName = [string]$entry["fileName"]
                        createdAt = [string]$entry["createdAt"]
                        updatedAt = [string]$entry["updatedAt"]
                        opCount = if ($entry.ContainsKey("opCount")) { [int]$entry["opCount"] } else { 0 }
                        sizeBytes = if ($entry.ContainsKey("sizeBytes")) { [long]$entry["sizeBytes"] } else { 0 }
                        lastWriteTicks = if ($entry.ContainsKey("lastWriteTicks")) { [long]$entry["lastWriteTicks"] } else { 0 }
                    }
                }
            }
        }
    } catch {
        $script:BoardIndex = @{}
    }
}

function Save-BoardIndex {
    try {
        $js = New-JsonSerializer
        $json = $js.Serialize($script:BoardIndex)
        Write-TextAtomic $IndexFile $json
    } catch {}
}

function Read-BoardMetaFromFile($file) {
    $js = New-JsonSerializer
    $raw = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
    $obj = $js.DeserializeObject($raw)
    if (-not $obj) { return $null }
    $id = if ($obj.ContainsKey("id")) { [string]$obj["id"] } else { [System.IO.Path]::GetFileNameWithoutExtension($file.Name) }
    $name = if ($obj.ContainsKey("name")) { [string]$obj["name"] } else { [System.IO.Path]::GetFileNameWithoutExtension($file.Name) }
    $updatedAt = if ($obj.ContainsKey("updatedAt")) { [string]$obj["updatedAt"] } else { $file.LastWriteTimeUtc.ToString("o") }
    $createdAt = if ($obj.ContainsKey("createdAt")) { [string]$obj["createdAt"] } else { $file.CreationTimeUtc.ToString("o") }
    $opCount = 0
    if ($obj.ContainsKey("ops") -and $obj["ops"] -ne $null) {
        $opCount = @($obj["ops"]).Count
    }
    return @{
        id = $id
        name = $name
        fileName = $file.Name
        createdAt = $createdAt
        updatedAt = $updatedAt
        opCount = $opCount
        sizeBytes = [long]$file.Length
        lastWriteTicks = [long]$file.LastWriteTimeUtc.Ticks
    }
}

function Sync-BoardIndex {
    $files = Get-ChildItem -Path $BoardsDir -Filter "*.json" -File | Where-Object { $_.Name -ne ".index.json" }
    $byFileName = @{}
    foreach ($k in $script:BoardIndex.Keys) {
        $entry = $script:BoardIndex[$k]
        if ($entry -and $entry.fileName) {
            $byFileName[$entry.fileName] = $entry
        }
    }

    $seenIds = @{}
    $dirty = $false
    foreach ($file in $files) {
        $cached = $byFileName[$file.Name]
        if ($cached -and $cached.lastWriteTicks -eq $file.LastWriteTimeUtc.Ticks -and $cached.sizeBytes -eq $file.Length) {
            $seenIds[$cached.id] = $true
            continue
        }
        try {
            $meta = Read-BoardMetaFromFile $file
            if ($meta) {
                $script:BoardIndex[$meta.id] = $meta
                $seenIds[$meta.id] = $true
                $dirty = $true
            }
        } catch {
            # Skip malformed JSON file
        }
    }

    $toRemove = @()
    foreach ($k in $script:BoardIndex.Keys) {
        if (-not $seenIds.ContainsKey($k)) {
            $toRemove += $k
        }
    }
    foreach ($k in $toRemove) {
        $script:BoardIndex.Remove($k)
        $dirty = $true
    }

    if ($dirty) {
        Save-BoardIndex
    }
}

function Update-IndexEntry([string]$id, [string]$name, [string]$filePath, [string]$createdAt, [string]$updatedAt, [int]$opCount) {
    $fi = Get-Item -LiteralPath $filePath -ErrorAction SilentlyContinue
    if (-not $fi) { return }
    $prev = $script:BoardIndex[$id]
    $script:BoardIndex[$id] = @{
        id = $id
        name = $name
        fileName = $fi.Name
        createdAt = if ($createdAt) { $createdAt } elseif ($prev) { $prev.createdAt } else { $fi.CreationTimeUtc.ToString("o") }
        updatedAt = if ($updatedAt) { $updatedAt } else { $fi.LastWriteTimeUtc.ToString("o") }
        opCount = $opCount
        sizeBytes = [long]$fi.Length
        lastWriteTicks = [long]$fi.LastWriteTimeUtc.Ticks
    }
    Save-BoardIndex
}

function Find-BoardFilePathById([string]$id) {
    if ($script:BoardIndex.ContainsKey($id)) {
        $entry = $script:BoardIndex[$id]
        $p = Join-Path $BoardsDir $entry.fileName
        if (Test-Path -LiteralPath $p) {
            return $p
        }
    }
    Sync-BoardIndex
    if ($script:BoardIndex.ContainsKey($id)) {
        $entry = $script:BoardIndex[$id]
        $p = Join-Path $BoardsDir $entry.fileName
        if (Test-Path -LiteralPath $p) {
            return $p
        }
    }
    return $null
}

function Find-BoardFileById([string]$id) {
    $path = Find-BoardFilePathById $id
    if (-not $path) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        $js = New-JsonSerializer
        $obj = $js.DeserializeObject($raw)
        if ($obj) {
            return @{ File = (Get-Item -LiteralPath $path); Data = $obj; Raw = $raw }
        }
    } catch {}
    return $null
}

function Get-UniqueBoardPath([string]$baseName, [string]$excludeFullPath = "") {
    $safe = Sanitize-FileName $baseName
    $candidate = Join-Path $BoardsDir "$safe.json"
    $i = 2
    while ((Test-Path -LiteralPath $candidate) -and ($candidate -ne $excludeFullPath)) {
        $candidate = Join-Path $BoardsDir "$safe ($i).json"
        $i++
    }
    return $candidate
}

function Maybe-BackupBoardFile([string]$id, [string]$filePath, [switch]$Force) {
    if (-not $filePath -or -not (Test-Path -LiteralPath $filePath)) { return }
    $now = [DateTime]::UtcNow
    if (-not $Force -and $LastBackupTime.ContainsKey($id)) {
        $elapsed = ($now - $LastBackupTime[$id]).TotalSeconds
        if ($elapsed -lt $BackupIntervalSec) { return }
    }
    try {
        $safeId = Sanitize-BoardId $id
        $stamp = $now.ToLocalTime().ToString("yyyyMMdd_HHmmss")
        $backupName = "${safeId}_${stamp}.json"
        $backupPath = Join-Path $BackupsDir $backupName
        if ((Test-Path -LiteralPath $backupPath) -and $Force) {
            for ($seq = 1; $seq -le 99; $seq++) {
                $candidateName = "${safeId}_${stamp}_$($seq.ToString('00')).json"
                $candidatePath = Join-Path $BackupsDir $candidateName
                if (-not (Test-Path -LiteralPath $candidatePath)) {
                    $backupName = $candidateName
                    $backupPath = $candidatePath
                    break
                }
            }
        }
        if (-not (Test-Path -LiteralPath $backupPath)) {
            [System.IO.File]::Copy($filePath, $backupPath, $false)
        }
        $LastBackupTime[$id] = $now

        # Rotate backups: keep only newest $MaxBackupsPerBoard per board
        $existing = @(Get-ChildItem -Path $BackupsDir -Filter "${safeId}_*.json" -File | Sort-Object -Property LastWriteTimeUtc -Descending)
        if ($existing.Count -gt $MaxBackupsPerBoard) {
            for ($i = $MaxBackupsPerBoard; $i -lt $existing.Count; $i++) {
                Remove-Item -LiteralPath $existing[$i].FullName -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {}
}

function Send-Response($res, [int]$statusCode, [string]$contentType, [byte[]]$bytes, [string]$cacheControl = "no-store, no-cache, must-revalidate") {
    $res.StatusCode = $statusCode
    $res.ContentType = $contentType
    $res.Headers["Cache-Control"] = $cacheControl
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.Close()
}

function Send-Json($res, [int]$statusCode, $data, [switch]$AsArray) {
    if ($AsArray) {
        $items = @($data)
        if ($items.Count -eq 0) {
            $json = "[]"
        } elseif ($items.Count -eq 1) {
            $one = ($items[0] | ConvertTo-Json -Compress -Depth 20)
            $json = "[$one]"
        } else {
            $json = ($items | ConvertTo-Json -Compress -Depth 20)
        }
    } else {
        $json = ($data | ConvertTo-Json -Compress -Depth 20)
    }
    $bytes = $utf8NoBom.GetBytes($json)
    Send-Response $res $statusCode "application/json; charset=utf-8" $bytes
}

function Read-BodyUtf8($req) {
    $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd()
    $reader.Close()
    return $text
}

function Read-BodyBytes($req) {
    $ms = New-Object System.IO.MemoryStream
    try {
        $req.InputStream.CopyTo($ms)
        return $ms.ToArray()
    } finally {
        $ms.Dispose()
    }
}

function Decode-HeaderOrQuery([string]$val) {
    if ([string]::IsNullOrEmpty($val)) { return "" }
    try {
        return [Uri]::UnescapeDataString($val)
    } catch {
        return $val
    }
}

function Find-PythonRunner {
    $candidates = @(
        @{ Name = "py"; Args = @("-3") },
        @{ Name = "py"; Args = @() },
        @{ Name = "python3"; Args = @() },
        @{ Name = "python"; Args = @() }
    )
    foreach ($cand in $candidates) {
        $cmd = Get-Command $cand.Name -ErrorAction SilentlyContinue
        if (-not $cmd) { continue }
        $exe = $cmd.Source
        if ($exe -like "*\Microsoft\WindowsApps\*") { continue }
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $exe
            $psi.Arguments = (($cand.Args + @("--version")) -join " ")
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEnd() + $p.StandardError.ReadToEnd()
            $p.WaitForExit(3000) | Out-Null
            if ($p.ExitCode -eq 0 -and $out -match "Python\s+([0-9]+\.[0-9]+(\.[0-9]+)?)") {
                return @{
                    Exe = $exe
                    BaseArgs = $cand.Args
                    Version = $Matches[1]
                }
            }
        } catch {}
    }
    return $null
}

Load-BoardIndex
Sync-BoardIndex
$PythonRunner = Find-PythonRunner

function Start-DeskHttpListener([int]$startPort, [int]$maxAttempts = 50) {
    $lastError = $null
    for ($i = 0; $i -le $maxAttempts; $i++) {
        $candidatePort = $startPort + $i
        $candidatePrefix = "http://localhost:$candidatePort/"
        $tryListener = New-Object System.Net.HttpListener
        $tryListener.Prefixes.Add($candidatePrefix)
        try {
            $tryListener.Start()
            return @{
                Listener = $tryListener
                Port = $candidatePort
                Prefix = $candidatePrefix
            }
        } catch {
            $lastError = $_
            try { $tryListener.Close() } catch {}
        }
    }

    # Final fallback: ask OS for any free ephemeral port
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $ephemeralPort = $null
        $tcp = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        try {
            $tcp.Start()
            $ephemeralPort = ([System.Net.IPEndPoint]$tcp.LocalEndpoint).Port
        } finally {
            try { $tcp.Stop() } catch {}
        }
        if ($ephemeralPort) {
            $candidatePrefix = "http://localhost:$ephemeralPort/"
            $tryListener = New-Object System.Net.HttpListener
            $tryListener.Prefixes.Add($candidatePrefix)
            try {
                $tryListener.Start()
                return @{
                    Listener = $tryListener
                    Port = $ephemeralPort
                    Prefix = $candidatePrefix
                }
            } catch {
                $lastError = $_
                try { $tryListener.Close() } catch {}
            }
        }
    }

    throw "Не удалось запустить HTTP-сервер ни на одном свободном порту (начиная с $startPort). Последняя ошибка: $($lastError.Exception.Message)"
}

$serverInfo = Start-DeskHttpListener -startPort $PreferredPort
$listener = $serverInfo.Listener
$Port = $serverInfo.Port
$Prefix = $serverInfo.Prefix

try {
    [System.IO.File]::WriteAllText($PortFile, [string]$Port, $utf8NoBom)
} catch {}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  Интерактивная доска запущена: $Prefix" -ForegroundColor Green
if ($Port -ne $PreferredPort) {
    Write-Host "  Порт $PreferredPort был занят, выбран свободный порт: $Port" -ForegroundColor Yellow
}
Write-Host "  Папка с холстами: $BoardsDir" -ForegroundColor Gray
Write-Host "  Картинки (ассеты): $AssetsDir" -ForegroundColor Gray
Write-Host "  Резервные копии:   $BackupsDir (до $MaxBackupsPerBoard на холст)" -ForegroundColor Gray
Write-Host "  Не закрывайте это окно во время работы с доской." -ForegroundColor Yellow
Write-Host "==========================================================" -ForegroundColor Cyan

# Open default browser automatically unless suppressed
if ($env:DESK_NO_BROWSER -ne "1") {
    Start-Process $Prefix
}

while ($listener.IsListening) {
    $ctx = $null
    try {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $res = $ctx.Response
        $path = $req.Url.AbsolutePath
        $method = $req.HttpMethod.ToUpperInvariant()

        if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/board.html")) {
            $bytes = [System.IO.File]::ReadAllBytes($BoardHtmlPath)
            Send-Response $res 200 "text/html; charset=utf-8" $bytes
        }
        elseif ($method -eq "GET" -and $path -eq "/api/health") {
            $pyVer = if ($PythonRunner) { $PythonRunner.Version } else { $null }
            Send-Json $res 200 @{
                ok = $true
                storage = "disk"
                formatVersion = 2
                assetsEnabled = $true
                backupsEnabled = $true
                boardsDir = $BoardsDir
                pythonVersion = $pyVer
            }
        }
        elseif ($method -eq "GET" -and $path.StartsWith("/api/asset/")) {
            $fileName = $path.Substring("/api/asset/".Length)
            if ($fileName -notmatch '^[a-f0-9]{16,64}\.(png|jpg|jpeg|webp|gif|bmp|svg)$') {
                Send-Json $res 400 @{ error = "Invalid asset name" }
                continue
            }
            $assetPath = Join-Path $AssetsDir $fileName
            if (-not (Test-Path -LiteralPath $assetPath)) {
                Send-Json $res 404 @{ error = "Asset not found" }
                continue
            }
            $ext = [System.IO.Path]::GetExtension($fileName)
            $mime = Get-MimeFromExt $ext
            $bytes = [System.IO.File]::ReadAllBytes($assetPath)
            Send-Response $res 200 $mime $bytes "public, max-age=31536000, immutable"
        }
        elseif ($method -eq "POST" -and $path -eq "/api/asset") {
            $ct = [string]$req.ContentType
            $imgBytes = $null
            $ext = "png"
            if ($ct -and $ct.ToLowerInvariant().StartsWith("application/json")) {
                $rawBody = Read-BodyUtf8 $req
                $js = New-JsonSerializer
                $payload = $js.DeserializeObject($rawBody)
                $dataUrl = if ($payload -and $payload.ContainsKey("dataUrl")) { [string]$payload["dataUrl"] } else { "" }
                if ($dataUrl -match '^data:(image/[a-zA-Z0-9+.-]+);base64,(.+)$') {
                    $ext = Get-ExtFromMime $Matches[1]
                    $imgBytes = [Convert]::FromBase64String($Matches[2])
                } else {
                    Send-Json $res 400 @{ error = "Invalid dataUrl" }
                    continue
                }
            } else {
                $ext = Get-ExtFromMime $ct
                $imgBytes = Read-BodyBytes $req
            }
            $saved = Save-AssetBytes $imgBytes $ext
            Send-Json $res 200 @{
                ok = $true
                url = $saved.url
                fileName = $saved.fileName
                size = $saved.size
                deduplicated = $saved.deduplicated
            }
        }
        elseif ($method -eq "GET" -and $path -eq "/api/boards") {
            Sync-BoardIndex
            $list = New-Object System.Collections.ArrayList
            foreach ($k in $script:BoardIndex.Keys) {
                $e = $script:BoardIndex[$k]
                [void]$list.Add(@{
                    id = $e.id
                    name = $e.name
                    fileName = $e.fileName
                    createdAt = $e.createdAt
                    updatedAt = $e.updatedAt
                    opCount = $e.opCount
                    sizeBytes = $e.sizeBytes
                })
            }
            $sorted = @($list | Sort-Object -Property updatedAt -Descending)
            Send-Json $res 200 $sorted -AsArray
        }
        elseif ($method -eq "GET" -and $path -eq "/api/board") {
            $id = $req.QueryString["id"]
            if ([string]::IsNullOrWhiteSpace($id)) {
                Send-Json $res 400 @{ error = "Missing id" }
                continue
            }
            $boardPath = Find-BoardFilePathById $id
            if (-not $boardPath) {
                Send-Json $res 404 @{ error = "Board not found" }
                continue
            }
            $bytes = [System.IO.File]::ReadAllBytes($boardPath)
            Send-Response $res 200 "application/json; charset=utf-8" $bytes
        }
        elseif ($method -eq "POST" -and $path -eq "/api/board") {
            $rawBody = Read-BodyUtf8 $req

            # Fast path: metadata supplied via headers or query (skips full JSON deserialization!)
            $hdrId = Decode-HeaderOrQuery $req.Headers["X-Board-Id"]
            if (-not $hdrId) { $hdrId = Decode-HeaderOrQuery $req.QueryString["id"] }
            $hdrName = Decode-HeaderOrQuery $req.Headers["X-Board-Name"]
            if (-not $hdrName) { $hdrName = Decode-HeaderOrQuery $req.QueryString["name"] }
            $hdrCreated = Decode-HeaderOrQuery $req.Headers["X-Board-CreatedAt"]
            if (-not $hdrCreated) { $hdrCreated = Decode-HeaderOrQuery $req.QueryString["createdAt"] }
            $hdrUpdated = Decode-HeaderOrQuery $req.Headers["X-Board-UpdatedAt"]
            if (-not $hdrUpdated) { $hdrUpdated = Decode-HeaderOrQuery $req.QueryString["updatedAt"] }
            $hdrOpCount = $req.Headers["X-Board-OpCount"]
            if (-not $hdrOpCount) { $hdrOpCount = $req.QueryString["opCount"] }

            $containsInlineImage = $rawBody.IndexOf('"data:image/', [StringComparison]::OrdinalIgnoreCase) -ge 0

            if ($hdrId -and -not $containsInlineImage) {
                $id = $hdrId
                $name = if ($hdrName) { $hdrName } else { "Без названия" }
                $opCount = 0
                [int]::TryParse([string]$hdrOpCount, [ref]$opCount) | Out-Null
                $updatedAt = if ($hdrUpdated) { $hdrUpdated } else { [DateTime]::UtcNow.ToString("o") }

                $oldPath = Find-BoardFilePathById $id
                $targetPath = Get-UniqueBoardPath $name $(if ($oldPath) { $oldPath } else { "" })

                if ($oldPath -and (Test-Path -LiteralPath $oldPath)) {
                    # Always force a backup if upgrading a legacy file that still had inline images
                    $oldSample = [System.IO.File]::ReadAllText($oldPath, [System.Text.Encoding]::UTF8)
                    $forceBackup = ($oldSample.IndexOf('"data:image/', [StringComparison]::OrdinalIgnoreCase) -ge 0)
                    Maybe-BackupBoardFile $id $oldPath -Force:$forceBackup
                }

                Write-TextAtomic $targetPath $rawBody
                if ($oldPath -and ($oldPath -ne $targetPath) -and (Test-Path -LiteralPath $oldPath)) {
                    Remove-Item -LiteralPath $oldPath -Force
                }

                Update-IndexEntry $id $name $targetPath $hdrCreated $updatedAt $opCount
                $savedSize = (Get-Item -LiteralPath $targetPath).Length
                Send-Json $res 200 @{
                    ok = $true
                    id = $id
                    name = $name
                    fileName = [System.IO.Path]::GetFileName($targetPath)
                    sizeBytes = [long]$savedSize
                    fastPath = $true
                }
                continue
            }

            # Fallback / migration path: parse JSON and extract inline data:image/* URLs to boards/assets/
            $js = New-JsonSerializer
            $obj = $js.DeserializeObject($rawBody)
            if ($null -eq $obj -or -not $obj.ContainsKey("id")) {
                Send-Json $res 400 @{ error = "Invalid board payload" }
                continue
            }
            $id = [string]$obj["id"]
            $name = if ($obj.ContainsKey("name")) { [string]$obj["name"] } else { "Без названия" }
            $createdAt = if ($obj.ContainsKey("createdAt")) { [string]$obj["createdAt"] } else { [DateTime]::UtcNow.ToString("o") }
            $updatedAt = if ($obj.ContainsKey("updatedAt")) { [string]$obj["updatedAt"] } else { [DateTime]::UtcNow.ToString("o") }
            $opCount = if ($obj.ContainsKey("ops") -and $obj["ops"] -ne $null) { @($obj["ops"]).Count } else { 0 }

            $oldPath = Find-BoardFilePathById $id
            $targetPath = Get-UniqueBoardPath $name $(if ($oldPath) { $oldPath } else { "" })

            if ($oldPath -and (Test-Path -LiteralPath $oldPath)) {
                Maybe-BackupBoardFile $id $oldPath -Force:$containsInlineImage
            }

            $extractedCount = Extract-DataUrlsFromBoardObject $obj
            $outJson = if ($extractedCount -gt 0) { $js.Serialize($obj) } else { $rawBody }

            Write-TextAtomic $targetPath $outJson
            if ($oldPath -and ($oldPath -ne $targetPath) -and (Test-Path -LiteralPath $oldPath)) {
                Remove-Item -LiteralPath $oldPath -Force
            }

            Update-IndexEntry $id $name $targetPath $createdAt $updatedAt $opCount
            $savedSize = (Get-Item -LiteralPath $targetPath).Length
            Send-Json $res 200 @{
                ok = $true
                id = $id
                name = $name
                fileName = [System.IO.Path]::GetFileName($targetPath)
                sizeBytes = [long]$savedSize
                extractedAssets = $extractedCount
                fastPath = $false
            }
        }
        elseif ($method -eq "GET" -and $path -eq "/api/backups") {
            $id = $req.QueryString["id"]
            if ([string]::IsNullOrWhiteSpace($id)) {
                Send-Json $res 400 @{ error = "Missing id" }
                continue
            }
            $safeId = Sanitize-BoardId $id
            $items = New-Object System.Collections.ArrayList
            foreach ($f in (Get-ChildItem -Path $BackupsDir -Filter "${safeId}_*.json" -File | Sort-Object -Property LastWriteTimeUtc -Descending)) {
                [void]$items.Add(@{
                    fileName = $f.Name
                    createdAt = $f.LastWriteTimeUtc.ToString("o")
                    sizeBytes = [long]$f.Length
                })
            }
            Send-Json $res 200 $items -AsArray
        }
        elseif ($method -eq "POST" -and $path -eq "/api/backups/restore") {
            $rawBody = Read-BodyUtf8 $req
            $js = New-JsonSerializer
            $payload = $js.DeserializeObject($rawBody)
            $id = if ($payload -and $payload.ContainsKey("id")) { [string]$payload["id"] } else { "" }
            $fileName = if ($payload -and $payload.ContainsKey("fileName")) { [string]$payload["fileName"] } else { "" }
            if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($fileName)) {
                Send-Json $res 400 @{ error = "Missing id or fileName" }
                continue
            }
            $safeId = Sanitize-BoardId $id
            if ($fileName -notmatch ('^' + [regex]::Escape($safeId) + '_[0-9]{8}_[0-9]{6}(?:_[0-9]{2})?\.json$')) {
                Send-Json $res 400 @{ error = "Invalid backup fileName" }
                continue
            }
            $backupPath = Join-Path $BackupsDir $fileName
            if (-not (Test-Path -LiteralPath $backupPath)) {
                Send-Json $res 404 @{ error = "Backup not found" }
                continue
            }
            $oldPath = Find-BoardFilePathById $id
            if ($oldPath -and (Test-Path -LiteralPath $oldPath)) {
                Maybe-BackupBoardFile $id $oldPath -Force
            }
            $backupBytes = [System.IO.File]::ReadAllBytes($backupPath)
            $targetPath = if ($oldPath) { $oldPath } else { Get-UniqueBoardPath "Восстановленный холст" "" }
            Write-BytesAtomic $targetPath $backupBytes
            $meta = Read-BoardMetaFromFile (Get-Item -LiteralPath $targetPath)
            if ($meta) {
                $script:BoardIndex[$meta.id] = $meta
                Save-BoardIndex
            }
            Send-Json $res 200 @{ ok = $true; id = $id; fileName = [System.IO.Path]::GetFileName($targetPath) }
        }
        elseif ($method -eq "POST" -and $path -eq "/api/rename") {
            $rawBody = Read-BodyUtf8 $req
            $js = New-JsonSerializer
            $payload = $js.DeserializeObject($rawBody)
            $id = [string]$payload["id"]
            $newName = ([string]$payload["name"]).Trim()
            if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($newName)) {
                Send-Json $res 400 @{ error = "Missing id or name" }
                continue
            }
            $existing = Find-BoardFileById $id
            if ($null -eq $existing) {
                Send-Json $res 404 @{ error = "Board not found" }
                continue
            }
            $obj = $existing.Data
            $obj["name"] = $newName
            $obj["updatedAt"] = [DateTime]::UtcNow.ToString("o")
            $targetPath = Get-UniqueBoardPath $newName $existing.File.FullName
            $updatedJson = $js.Serialize($obj)
            Write-TextAtomic $targetPath $updatedJson
            if ($existing.File.FullName -ne $targetPath -and (Test-Path -LiteralPath $existing.File.FullName)) {
                Remove-Item -LiteralPath $existing.File.FullName -Force
            }
            $opCount = if ($obj.ContainsKey("ops") -and $obj["ops"] -ne $null) { @($obj["ops"]).Count } else { 0 }
            Update-IndexEntry $id $newName $targetPath ([string]$obj["createdAt"]) ([string]$obj["updatedAt"]) $opCount
            Send-Json $res 200 @{
                ok = $true
                id = $id
                name = $newName
                fileName = [System.IO.Path]::GetFileName($targetPath)
                updatedAt = $obj["updatedAt"]
            }
        }
        elseif ($method -eq "DELETE" -and $path -eq "/api/board") {
            $id = $req.QueryString["id"]
            if ([string]::IsNullOrWhiteSpace($id)) {
                Send-Json $res 400 @{ error = "Missing id" }
                continue
            }
            $existingPath = Find-BoardFilePathById $id
            if (-not $existingPath) {
                Send-Json $res 404 @{ error = "Board not found" }
                continue
            }
            # Keep one safety backup before deleting
            Maybe-BackupBoardFile $id $existingPath -Force
            Remove-Item -LiteralPath $existingPath -Force
            $script:BoardIndex.Remove($id)
            Save-BoardIndex
            Send-Json $res 200 @{ ok = $true; id = $id }
        }
        elseif ($method -eq "POST" -and $path -eq "/api/python") {
            if ($null -eq $PythonRunner) {
                Send-Json $res 200 @{
                    ok = $false
                    stdout = ""
                    stderr = "Python не найден в системе. Установите Python 3 и перезапустите start_desk.bat."
                    exitCode = -1
                    elapsedMs = 0
                }
                continue
            }

            $rawBody = Read-BodyUtf8 $req
            $js = New-JsonSerializer
            $payload = $js.DeserializeObject($rawBody)
            $code = if ($payload -and $payload.ContainsKey("code")) { [string]$payload["code"] } else { "" }
            $stdinText = if ($payload -and $payload.ContainsKey("stdin") -and $null -ne $payload["stdin"]) { [string]$payload["stdin"] } else { "" }

            $tmpFile = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "desk_py_" + [Guid]::NewGuid().ToString("N") + ".py")
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                [System.IO.File]::WriteAllText($tmpFile, $code, $utf8NoBom)

                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $PythonRunner.Exe
                $argParts = @($PythonRunner.BaseArgs) + @("-X", "utf8", "`"$tmpFile`"")
                $psi.Arguments = ($argParts -join " ")
                $psi.WorkingDirectory = $RootDir
                $psi.RedirectStandardInput = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8"
                $psi.EnvironmentVariables["PYTHONUTF8"] = "1"

                $proc = [System.Diagnostics.Process]::Start($psi)
                if (-not [string]::IsNullOrEmpty($stdinText)) {
                    $writer = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, $utf8NoBom)
                    $writer.Write($stdinText)
                    $writer.Flush()
                    $writer.Close()
                } else {
                    $proc.StandardInput.Close()
                }

                $outTask = $proc.StandardOutput.ReadToEndAsync()
                $errTask = $proc.StandardError.ReadToEndAsync()
                $exited = $proc.WaitForExit(10000)
                $timedOut = $false
                if (-not $exited) {
                    try { $proc.Kill() } catch {}
                    $timedOut = $true
                } else {
                    $proc.WaitForExit()
                }

                $sw.Stop()
                $stdout = $outTask.GetAwaiter().GetResult()
                $stderr = $errTask.GetAwaiter().GetResult()
                # Replace temp filename with friendly main.py in tracebacks
                if ($stderr) {
                    $stderr = $stderr.Replace($tmpFile, "main.py")
                }
                if ($timedOut) {
                    $stderr = ($stderr + "`n[Превышен лимит времени 10 сек. — выполнение остановлено]").Trim()
                }
                $exitCode = if ($timedOut) { -1 } else { $proc.ExitCode }

                Send-Json $res 200 @{
                    ok = ($exitCode -eq 0 -and -not $timedOut)
                    stdout = $stdout
                    stderr = $stderr
                    exitCode = $exitCode
                    elapsedMs = [int]$sw.ElapsedMilliseconds
                    version = $PythonRunner.Version
                }
            } finally {
                if (Test-Path $tmpFile) {
                    Remove-Item -Path $tmpFile -Force -ErrorAction SilentlyContinue
                }
            }
        }
        else {
            Send-Json $res 404 @{ error = "Not found" }
        }
    } catch {
        try {
            if ($ctx -and $ctx.Response -and $ctx.Response.OutputStream.CanWrite) {
                Send-Json $ctx.Response 500 @{ error = $_.Exception.Message }
            }
        } catch {}
    }
}
