# 笑笑派节点工作室-Pi节点守护管家 v4（看门狗）
# 每30秒检查：Docker、Pi软件（含未响应假死）、节点容器、内存、磁盘空间
# 发现异常自动恢复并写日志。不会删除任何数据，不会重建容器。
# 停止方法：关闭窗口，或按 Ctrl+C

$Host.UI.RawUI.WindowTitle = "笑笑派节点工作室-Pi节点守护管家"
$LogFile = Join-Path $PSScriptRoot "watchdog.log"
$CheckSeconds = 30
$CooldownSeconds = 300
$LastFix = @{}
$HangCount = 0        # Pi 软件连续未响应次数
$HangLimit = 2        # 连续2次（约1分钟）未响应就重启，快速恢复

$script:LastLogMsg = ""
function Log($msg) {
    # 同一句话不重复刷屏：没问题时窗口安安静静，只有状态变化才出新行
    if ($msg -eq $script:LastLogMsg) { return }
    $script:LastLogMsg = $msg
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
    # 强力清干净：先按进程名结束，再用 taskkill 补杀残留，最后单独终止 docker-desktop 这个 WSL 发行版
    # Docker 界面进程已死时终止发行版不会弹报错窗；不关整个 WSL，不动其他 Linux
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match "docker" } | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    foreach ($img in @("Docker Desktop.exe","com.docker.backend.exe","com.docker.build.exe","com.docker.dev-envs.exe","com.docker.service","vpnkit.exe")) {
        & taskkill /F /IM $img 2>$null | Out-Null
    }
    Start-Sleep -Seconds 2
    try { & wsl --terminate docker-desktop 2>$null | Out-Null } catch {}
    Start-Sleep -Seconds 3
    $left = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match "docker" })
    if ($left.Count -gt 0) {
        Log "Docker 残留进程还没清干净：$(($left | ForEach-Object { $_.ProcessName }) -join ', ')"
    } else {
        Log "Docker 进程已全部结束，docker-desktop 发行版已终止"
    }
}


function Recover-DockerFull($reason) {
    # 一次走完并验到引擎真正就绪才算恢复；没就绪自动再来，最多3轮，不用手动点
    for ($round = 1; $round -le 3; $round++) {
        Log "$reason：第 $round 轮恢复，结束 Docker 应用和全部后台进程（只结束 Docker 的），重新打开..."
        Stop-DockerProcesses
        Start-Sleep -Seconds 5
        if (-not (Start-DockerDesktop)) {
            Log "找不到 Docker Desktop 程序，请检查 Docker 是否安装"
            return $false
        }
        if (Wait-DockerReady) { Log "Docker 已恢复正常运作（第 $round 轮）"; return $true }
        Log "第 $round 轮没拉起来，自动进入下一轮"
    }
    Log "警告：3轮都没把 Docker 拉起来，请截图日志找阿乐（不要删镜像和数据）"
    return $false
}

function Wait-DockerReady {
    # 等引擎真正就绪，最多等3分钟；起不来就全清进程再拉一次，确保能打开能运作
    for ($i = 1; $i -le 18; $i++) {
        Start-Sleep -Seconds 10
        if (Test-Docker) { Log "Docker 引擎已就绪，正常运作"; return $true }
        if ($i -eq 9) {
            Log "Docker 启动卡住1分半还没就绪，全清进程后重新拉起..."
            Stop-DockerProcesses
            Start-Sleep -Seconds 5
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
    if ($exe) {
        # Pi 软件自己的滚动日志不进守护窗口，窗口只显示守护管家的行
        Start-Process $exe -RedirectStandardOutput "$env:TEMP\pi-app-out.log" -RedirectStandardError "$env:TEMP\pi-app-err.log"
        return $true
    }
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




function Fix-DuplicateNetwork {
    # 两个同名 pi-network_default 网络会让容器起不来（ambiguous）：删掉没挂容器的那个空网络
    try {
        $ids = @(& docker network ls --filter "name=pi-network_default" --format "{{.ID}}" 2>$null)
        if ($ids.Count -gt 1) {
            foreach ($id in $ids) {
                $containers = & docker network inspect $id --format "{{len .Containers}}" 2>$null
                if ($containers -eq "0") {
                    Log "发现重复的 pi-network_default 网络，删掉空的那个 $id"
                    & docker network rm $id 2>$null | Out-Null
                }
            }
        }
    } catch {}
}


function Fix-DuplicateNetwork {
    # 两个同名 pi-network_default 网络会让容器起不来（ambiguous报错）：删掉空的那个
    try {
        $nets = @(& docker network ls --format "{{.ID}} {{.Name}}" 2>$null | Where-Object { $_ -match "pi-network_default" })
        if ($nets.Count -gt 1) {
            foreach ($line in $nets) {
                $id = ($line -split "\s+")[0]
                $containers = & docker network inspect -f "{{json .Containers}}" $id 2>$null
                if ($containers -eq "{}" -or $containers -eq "null") {
                    Log "发现重复的 pi-network_default 网络，删掉空的那个 $id"
                    & docker network rm $id 2>$null | Out-Null
                }
            }
        }
    } catch {}
}

Log "笑笑派节点工作室-Pi节点守护管家 v4 启动，每 $CheckSeconds 秒检查一次。关闭窗口即停止。"
$script:MemHighCount = 0

while ($true) {
    try {
        $dockerOk = Test-Docker

        # 1) Docker 引擎
        if (-not $dockerOk) {
            if (CanFix "docker") {
                $dockerProc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match "docker" })
                if ($dockerProc.Count -gt 0) {
                    # 引擎假死但后台进程还在：一次走完，不干等、不反复拉
                    $ok = Recover-DockerFull "Docker 引擎假死（命令无响应）"
                    if (-not $ok) { Log "这次没拉起来，5分钟后自动再试一次；反复失败请截图日志找阿乐" }
                } else {
                    Log "Docker 没在跑，正在拉起 Docker Desktop..."
                    if (Start-DockerDesktop) {
                        $ok = Wait-DockerReady
                        if (-not $ok) { Log "Docker 拉起后没就绪，5分钟后自动再试一次" }
                    } else { Log "找不到 Docker Desktop 程序，请检查 Docker 是否安装" }
                }
                MarkFix "docker"
            }
        } else {
            Fix-DuplicateNetwork
            # 2) 节点容器
            Fix-DuplicateNetwork
            $foundAny = $false
            foreach ($name in @("testnet2", "mainnet", "pi-node")) {
                if (Test-ContainerExists $name) {
                    $foundAny = $true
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
                # 已知容器名一个都找不到。先分清：是真没容器，还是容器换了名字。
                $allContainers = @(& docker ps -aq 2>$null)
                if ($allContainers.Count -gt 0) {
                    # 有别的容器在跑，名字不在已知列表里，不乱重启，只提醒一次
                    if (CanFix "container-unknown") {
                        Log "没找到已知节点容器（testnet2/mainnet/pi-node），但 Docker 里有其他容器，不自动处理，请截图 Docker 容器页找阿乐确认"
                        MarkFix "container-unknown"
                    }
                } elseif (CanFix "container-missing") {
                    # 镜像在、容器不显示：两步在同一次恢复里走完，中间不再等5分钟
                    # 不手动 docker run 重建，避免参数写错丢数据
                    Log "节点容器不显示（Docker 里一个容器都没有），第一步：Docker 全部退出再重新拉起..."
                    $ok = Recover-DockerFull "容器不显示"
                    $back = $false
                    if ($ok) {
                        Start-Sleep -Seconds 20
                        foreach ($name in @("testnet2", "mainnet", "pi-node")) {
                            if (Test-ContainerExists $name) { $back = $true }
                        }
                    }
                    if ($back) {
                        Log "容器已回来，下轮检查它是否正常运行"
                    } else {
                        Log "容器还没回来，第二步：重启 Pi 软件，让它自己把容器拉起来..."
                        Get-PiProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
                        Start-Sleep -Seconds 5
                        if (Start-PiApp) {
                            Log "Pi 软件已重新打开，等60秒看容器回来没有..."
                            Start-Sleep -Seconds 60
                            foreach ($name in @("testnet2", "mainnet", "pi-node")) {
                                if (Test-ContainerExists $name) { $back = $true }
                            }
                            if ($back) { Log "容器已回来，下轮检查它是否正常运行" }
                            else { Log "警告：两步都试了容器还没回来，停止自动处理5分钟，请截图日志找阿乐人工排查（不要删镜像和数据）" }
                        } else {
                            Log "找不到 Pi 软件位置，请手动打开一次 Pi 软件"
                        }
                    }
                    MarkFix "container-missing"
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
                    $ok = Recover-DockerFull "内存占用 $usedPct% 连续3次超92%"
                    $os2 = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
                    if ($os2) {
                        $afterPct = [math]::Round((1 - $os2.FreePhysicalMemory / $os2.TotalVisibleMemorySize) * 100)
                        Log "内存处理完：处理前 $usedPct%，现在 $afterPct%。容器随后自动拉起"
                    }
                    $script:MemHighCount = 0
                    MarkFix "memfull"
                }
            } else {
                $script:MemHighCount = 0
            }
        }
    } catch {
        Log "检查出错: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds $CheckSeconds
}
