$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Web.Extensions

$RootDir = $PSScriptRoot
$BoardsDir = Join-Path $RootDir "boards"
$BoardHtmlPath = Join-Path $RootDir "board.html"
$Port = 8765
$Prefix = "http://localhost:$Port/"

if (-not (Test-Path $BoardsDir)) {
    New-Item -ItemType Directory -Path $BoardsDir | Out-Null
}

function New-JsonSerializer {
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = 67108864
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

function Find-BoardFileById([string]$id) {
    $js = New-JsonSerializer
    foreach ($file in (Get-ChildItem -Path $BoardsDir -Filter "*.json" -File)) {
        try {
            $raw = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
            $obj = $js.DeserializeObject($raw)
            if ($obj -and $obj["id"] -eq $id) {
                return @{ File = $file; Data = $obj; Raw = $raw }
            }
        } catch {
            # Skip malformed JSON file
        }
    }
    return $null
}

function Get-UniqueBoardPath([string]$baseName, [string]$excludeFullPath = "") {
    $safe = Sanitize-FileName $baseName
    $candidate = Join-Path $BoardsDir "$safe.json"
    $i = 2
    while ((Test-Path $candidate) -and ($candidate -ne $excludeFullPath)) {
        $candidate = Join-Path $BoardsDir "$safe ($i).json"
        $i++
    }
    return $candidate
}

function Send-Response($res, [int]$statusCode, [string]$contentType, [byte[]]$bytes) {
    $res.StatusCode = $statusCode
    $res.ContentType = $contentType
    $res.Headers["Cache-Control"] = "no-store, no-cache, must-revalidate"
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
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    Send-Response $res $statusCode "application/json; charset=utf-8" $bytes
}

function Read-BodyUtf8($req) {
    $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd()
    $reader.Close()
    return $text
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

$PythonRunner = Find-PythonRunner

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($Prefix)
$listener.Start()

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  Интерактивная доска запущена: $Prefix" -ForegroundColor Green
Write-Host "  Папка с холстами: $BoardsDir" -ForegroundColor Gray
Write-Host "  Не закрывайте это окно во время работы с доской." -ForegroundColor Yellow
Write-Host "==========================================================" -ForegroundColor Cyan

# Open default browser automatically unless suppressed
if ($env:DESK_NO_BROWSER -ne "1") {
    Start-Process $Prefix
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

while ($listener.IsListening) {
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
                boardsDir = $BoardsDir
                pythonVersion = $pyVer
            }
        }
        elseif ($method -eq "GET" -and $path -eq "/api/boards") {
            $js = New-JsonSerializer
            $list = New-Object System.Collections.ArrayList
            foreach ($file in (Get-ChildItem -Path $BoardsDir -Filter "*.json" -File)) {
                try {
                    $raw = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
                    $obj = $js.DeserializeObject($raw)
                    if (-not $obj) { continue }
                    $id = if ($obj.ContainsKey("id")) { [string]$obj["id"] } else { [System.IO.Path]::GetFileNameWithoutExtension($file.Name) }
                    $name = if ($obj.ContainsKey("name")) { [string]$obj["name"] } else { [System.IO.Path]::GetFileNameWithoutExtension($file.Name) }
                    $updatedAt = if ($obj.ContainsKey("updatedAt")) { [string]$obj["updatedAt"] } else { $file.LastWriteTimeUtc.ToString("o") }
                    $createdAt = if ($obj.ContainsKey("createdAt")) { [string]$obj["createdAt"] } else { $file.CreationTimeUtc.ToString("o") }
                    $opCount = 0
                    if ($obj.ContainsKey("ops") -and $obj["ops"] -ne $null) {
                        $opCount = @($obj["ops"]).Count
                    }
                    [void]$list.Add(@{
                        id = $id
                        name = $name
                        fileName = $file.Name
                        createdAt = $createdAt
                        updatedAt = $updatedAt
                        opCount = $opCount
                    })
                } catch {
                    # Skip unreadable file
                }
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
            $found = Find-BoardFileById $id
            if ($null -eq $found) {
                Send-Json $res 404 @{ error = "Board not found" }
                continue
            }
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($found.Raw)
            Send-Response $res 200 "application/json; charset=utf-8" $bytes
        }
        elseif ($method -eq "POST" -and $path -eq "/api/board") {
            $rawBody = Read-BodyUtf8 $req
            $js = New-JsonSerializer
            $obj = $js.DeserializeObject($rawBody)
            if ($null -eq $obj -or -not $obj.ContainsKey("id")) {
                Send-Json $res 400 @{ error = "Invalid board payload" }
                continue
            }
            $id = [string]$obj["id"]
            $name = if ($obj.ContainsKey("name")) { [string]$obj["name"] } else { "Без названия" }

            $existing = Find-BoardFileById $id
            $oldPath = if ($existing) { $existing.File.FullName } else { "" }
            $targetPath = Get-UniqueBoardPath $name $oldPath

            [System.IO.File]::WriteAllText($targetPath, $rawBody, $utf8NoBom)
            if ($oldPath -and ($oldPath -ne $targetPath) -and (Test-Path $oldPath)) {
                Remove-Item -Path $oldPath -Force
            }

            Send-Json $res 200 @{
                ok = $true
                id = $id
                name = $name
                fileName = [System.IO.Path]::GetFileName($targetPath)
            }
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
            [System.IO.File]::WriteAllText($targetPath, $updatedJson, $utf8NoBom)
            if ($existing.File.FullName -ne $targetPath -and (Test-Path $existing.File.FullName)) {
                Remove-Item -Path $existing.File.FullName -Force
            }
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
            $existing = Find-BoardFileById $id
            if ($null -eq $existing) {
                Send-Json $res 404 @{ error = "Board not found" }
                continue
            }
            Remove-Item -Path $existing.File.FullName -Force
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
                # Replace temp filename with friendly <board.py> in tracebacks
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
