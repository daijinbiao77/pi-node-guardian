# 笑笑派节点工作室-Pi节点守护管家 v4（看门狗）
# 每30秒检查：Docker、Pi软件（含未响应假死）、节点容器、区块高度、磁盘空间
# 发现异常自动恢复并写日志。不会删除任何数据，不会重建容器。
# 停止方法：关闭窗口，或按 Ctrl+C

$Host.UI.RawUI.WindowTitle = "笑笑派节点工作室-Pi节点守护管家"
$LogFile = Join-Path $PSScriptRoot "watchdog.log"
$CheckSeconds = 30
$CooldownSeconds = 300
$LastFix = @{}
$HangCount = 0        # Pi 软件连续未响应次数
$HangLimit = 2        # 连续2次（约1分钟）未响应就重启，快速恢复

function Log($msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}
function CanFix($key) {
    if (-not $LastFix.ContainsKey($key)) { return $true }
    return ((Get-Date) - $LastFix[$key]).TotalSeconds -ge $CooldownSeconds
}
function MarkFix($key) { $LastFix[$key] = Get-Date }

function Test-Docker {
    try {
        $job = Start-Job { & docker info --format "{{.ServerVersion}}" 2>$null }
        if (Wait-Job $job -Timeout 15) {
            $out = Receive-Job $job
            Remove-Job $job -Force
            return [bool]$out
        }
        Remove-Job $job -Force
        return $false   # docker 命令15秒没返回 = 引擎假死
    } catch { return $false }
}

function Start-DockerDesktop {
    $paths = @(
        "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe",
        "${env:ProgramFiles(x86)}\Docker\Docker\Docker Desktop.exe"
    )
    foreach ($p in $paths) {
        if (Test-Path $p) { Start-Process $p; return $true }
    }
    return $false
}

function Stop-DockerProcesses {
    # 清理干净所有 Docker 后台进程，避免残留进程占内存、卡引擎
    # 后台进程+应用全部结束：所有名字带 docker 的进程一个不留
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match "docker" } | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process -Name "vpnkit" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $left = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match "docker" })
    if ($left.Count -gt 0) {
        Log "Docker 残留进程还没清干净：$(($left | ForEach-Object { $_.ProcessName }) -join ', ')，再杀一次"
        $left | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }
}
function Restart-DockerDesktop {
    Stop-DockerProcesses
    return (Start-DockerDesktop)
}

function Wait-DockerReady {
    # 等引擎真正就绪，最多等3分钟；起不来就全清进程+关WSL再拉一次，确保能打开能运作
    for ($i = 1; $i -le 18; $i++) {
        Start-Sleep -Seconds 10
        if (Test-Docker) { Log "Docker 引擎已就绪，正常运作"; return $true }
        if ($i -eq 9) {
            Log "Docker 启动卡住1分半还没就绪，全清进程+关WSL释放内存后重新拉起..."
            Stop-DockerProcesses
            try { & wsl --shutdown 2>$null | Out-Null } catch {}
            Start-Sleep -Seconds 8
            Start-DockerDesktop | Out-Null
        }
    }
    Log "警告：Docker 3分钟还没就绪，停止自动处理，请截图日志找阿乐（不要删镜像和数据）"
    return $false
}
function Find-PiExe {
    $candidates = @(
        "$env:LOCALAPPDATA\Programs\pi-network\Pi Network.exe",
        "$env:LOCALAPPDATA\Programs\Pi Network\Pi Network.exe",
        "$env:ProgramFiles\Pi Network\Pi Network.exe",
        "$env:LOCALAPPDATA\Programs\pi-node\Pi Node.exe",
        "$env:ProgramFiles\Pi Node\Pi Node.exe"
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    $lnk = Get-ChildItem "$env:APPDATA\Microsoft\Windows\Start Menu\Programs" -Recurse -Filter "*Pi*.lnk" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($lnk) {
        $shell = New-Object -ComObject WScript.Shell
        $target = $shell.CreateShortcut($lnk.FullName).TargetPath
        if ($target -and (Test-Path $target)) { return $target }
    }
    return $null
}

function Get-PiProcesses {
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match "Pi Network|PiNode|pi-network|pi-node"
    })
}

function Start-PiApp {
    $exe = Find-PiExe
    if ($exe) { Start-Process $exe; return $true }
    return $false
}

function Test-ContainerExists($name) {
    try { & docker inspect $name 2>$null | Out-Null; return ($LASTEXITCODE -eq 0) }
    catch { return $false }
}
function Test-ContainerRunning($name) {
    try {
        $state = & docker inspect -f "{{.State.Running}}" $name 2>$null
        return ($state -eq "true")
    } catch { return $false }
}


function Get-BlockHeight {
    # 查本地 Horizon 接口的最新区块高度，查不到返回 $null
    try {
        $resp = Invoke-RestMethod -Uri "http://127.0.0.1:31401/" -TimeoutSec 10 -ErrorAction Stop
        if ($resp.history_latest_ledger) { return [long]$resp.history_latest_ledger }
        if ($resp.core_latest_ledger) { return [long]$resp.core_latest_ledger }
        return $null
    } catch { return $null }
}

Log "笑笑派节点工作室-Pi节点守护管家 v4 启动，每 $CheckSeconds 秒检查一次。关闭窗口即停止。"
$seenContainer = $false
$script:MemHighCount = 0
$script:DockerFailCount = 0
$LastBlock = $null
$LastBlockTime = Get-Date
$BlockStuckMinutes = 15   # 区块15分钟不涨判定同步卡死

while ($true) {
    try {
        $dockerOk = Test-Docker

        # 1) Docker 引擎
        if (-not $dockerOk) {
            $script:DockerFailCount++
            if ($script:DockerFailCount -ge 4 -and (CanFix "wslshutdown")) {
                Log "Docker 连续拉不起来，内存可能被 WSL 占满，执行 wsl --shutdown 强制释放内存..."
                try { & wsl --shutdown 2>$null | Out-Null } catch {}
                Start-Sleep -Seconds 8
                Log "WSL 已关闭释放内存，重新拉起 Docker Desktop..."
                Start-DockerDesktop | Out-Null
                $script:DockerFailCount = 0
                MarkFix "wslshutdown"; MarkFix "docker"
            } elseif (CanFix "docker") {
                $dockerProc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match "docker" })
                if ($dockerProc.Count -gt 0) {
                    Log "Docker 引擎假死（命令无响应），后台进程和应用全部结束，关WSL释放内存，重新打开..."
                    Stop-DockerProcesses
                    try { & wsl --shutdown 2>$null | Out-Null } catch {}
                    Start-Sleep -Seconds 8
                    Start-DockerDesktop | Out-Null
                    Wait-DockerReady | Out-Null
                } else {
                    Log "Docker 没在跑，正在拉起 Docker Desktop..."
                    if (Start-DockerDesktop) { Log "已启动 Docker Desktop，等它就绪" }
                    else { Log "找不到 Docker Desktop 程序，请检查 Docker 是否安装" }
                }
                MarkFix "docker"
            }
        } else {
            $script:DockerFailCount = 0
            # 2) 节点容器
            $foundAny = $false
            foreach ($name in @("testnet2", "mainnet", "pi-node")) {
                if (Test-ContainerExists $name) {
                    $foundAny = $true
                    $seenContainer = $true
                    if (-not (Test-ContainerRunning $name)) {
                        if (CanFix "container-$name") {
                            Log "容器 $name 没在跑，正在启动..."
                            & docker start $name 2>$null | Out-Null
                            Start-Sleep -Seconds 3
                            if (Test-ContainerRunning $name) { Log "容器 $name 已恢复运行" }
                            else { Log "容器 $name 启动失败，反复失败请截图日志找阿乐" }
                            MarkFix "container-$name"
                        }
                    }
                }
            }
            if (-not $foundAny) {
                # 镜像在、容器不显示：分两步自动拉起
                # 第一步重启 Docker；还不回来，第二步重启 Pi 软件，让 Pi 软件自己把容器建回来
                # 不手动 docker run 重建，避免参数写错丢数据
                if (CanFix "container-missing") {
                    if (-not $script:MissingStage) { $script:MissingStage = 0 }
                    $script:MissingStage++
                    if ($script:MissingStage -eq 1) {
                        Log "节点容器不显示（镜像还在）、区块不同步，第一步：Docker 全部退出（后台进程+应用全清）再重新拉起..."
                        Stop-DockerProcesses
                        try { & wsl --shutdown 2>$null | Out-Null } catch {}
                        Start-Sleep -Seconds 8
                        Log "Docker 已全部退出、内存已释放，正在重新拉起 Docker Desktop..."
                        Start-DockerDesktop | Out-Null
                        Log "Docker 已重新拉起，等引擎就绪，下轮检查容器和区块是否回来"
                    } elseif ($script:MissingStage -eq 2) {
                        Log "容器还没回来，第二步：重启 Pi 软件，让它自己把容器拉起来..."
                        Get-PiProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
                        Start-Sleep -Seconds 5
                        if (Start-PiApp) { Log "Pi 软件已重新打开，等它建容器" }
                        else { Log "找不到 Pi 软件位置，请手动打开一次 Pi 软件" }
                    } else {
                        Log "警告：两步都试了容器还没回来，停止自动处理，请截图日志找阿乐人工排查（不要删镜像和数据）"
                        $script:MissingStage = 0
                    }
                    MarkFix "container-missing"
                }
            } else {
                $script:MissingStage = 0
            }


            # 3.5) 区块高度：窗口能点但区块不跳 = 假在线，重启容器
            $block = Get-BlockHeight
            if ($null -ne $block) {
                if ($null -eq $LastBlock -or $block -gt $LastBlock) {
                    $LastBlock = $block
                    $LastBlockTime = Get-Date
                } else {
                    $stuckMin = ((Get-Date) - $LastBlockTime).TotalMinutes
                    if ($stuckMin -ge $BlockStuckMinutes -and (CanFix "blockstuck")) {
                        Log "区块卡死：高度 $block 已 $BlockStuckMinutes 分钟不涨，正在重启节点容器..."
                        foreach ($name in @("testnet2", "mainnet", "pi-node")) {
                            if ((Test-ContainerExists $name) -and (Test-ContainerRunning $name)) {
                                & docker restart $name 2>$null | Out-Null
                                Log "容器 $name 已重启，等区块恢复跳动"
                            }
                        }
                        $LastBlockTime = Get-Date
                        MarkFix "blockstuck"
                    }
                }
            }
        }

        # 4) Pi 软件：没跑拉起，未响应假死重启
        $piProcs = Get-PiProcesses
        if ($piProcs.Count -eq 0) {
            $HangCount = 0
            if (CanFix "piapp") {
                if (Start-PiApp) { Log "Pi 软件没在跑，已重新打开" }
                else { Log "Pi 软件没在跑，但找不到程序位置，请手动打开一次" }
                MarkFix "piapp"
            }
        } else {
            $mainProc = $piProcs | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($mainProc -and -not $mainProc.Responding) {
                $HangCount++
                Log "Pi 软件未响应（第 $HangCount 次），连续 $HangLimit 次将自动重启"
                if ($HangCount -ge $HangLimit -and (CanFix "pihang")) {
                    Log "Pi 软件假死，正在杀掉重开..."
                    $piProcs | Stop-Process -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 5
                    if (Start-PiApp) { Log "Pi 软件已重新打开" }
                    $HangCount = 0
                    MarkFix "pihang"
                }
            } else {
                $HangCount = 0
            }
        }

        # 5) 磁盘空间（C盘低于10GB报警）
        if (CanFix "disklog") {
            $c = Get-PSDrive C -ErrorAction SilentlyContinue
            if ($c -and ($c.Free / 1GB) -lt 10) {
                Log ("警告：C盘只剩 {0:N1} GB，空间不足会导致节点卡死，请清理" -f ($c.Free / 1GB))
            }
            MarkFix "disklog"
        }

        # 6) 内存监护：占用超92%连续3次，重启Docker释放内存
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os) {
            $usedPct = [math]::Round((1 - $os.FreePhysicalMemory / $os.TotalVisibleMemorySize) * 100)
            if ($usedPct -ge 92) {
                $script:MemHighCount++
                $top = Get-Process -ErrorAction SilentlyContinue | Sort-Object WorkingSet64 -Descending | Select-Object -First 1
                Log "内存占用 $usedPct%（第 $script:MemHighCount 次），连续3次将重启Docker释放内存。吃内存最多：$($top.ProcessName) $([math]::Round($top.WorkingSet64/1GB,1))GB"
                if ($script:MemHighCount -ge 3 -and (CanFix "memfull")) {
                    Log "内存满了，正在全清 Docker 进程并重启释放内存..."
                    Restart-DockerDesktop | Out-Null
                    Wait-DockerReady | Out-Null
                    Log "内存释放完成，容器随后自动拉起"
                    $script:MemHighCount = 0
$script:DockerFailCount = 0
                    MarkFix "memfull"
                }
            } else {
                $script:MemHighCount = 0
$script:DockerFailCount = 0
            }
        }
    } catch {
        Log "检查出错: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds $CheckSeconds
}
