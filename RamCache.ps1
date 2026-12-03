# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
[CmdletBinding()]
param(
    [ValidateSet('Menu','Setup','Rebuild','Clean','Restore','Status','ArmRelease','StartDisk','StopDisk')]
    [string]$Action = 'Menu',
    [int]$SizeMB = 1024,
    [string]$CallerSid = '',
    [switch]$Force,
    [switch]$NoPause,
    [switch]$Manual
)
$ErrorActionPreference = 'Stop'
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$appDir = Join-Path (Join-Path $env:ProgramData 'AzurPromiliaRamCache') $sid
$stateFile = Join-Path $appDir 'state.json'
$installedScript = Join-Path $appDir 'RamCache.ps1'
$mountTask = 'AzurPromilia-RamCache-' + $sid
$cleanTask = 'AzurPromilia-RamCache-Clean-' + $sid
$imdisk = Join-Path $env:SystemRoot 'System32\imdisk.exe'
$ramdyn = Join-Path $appDir 'RamDyn.exe'
$ramdynHash = '97E29F5CF28115726A480C5A2289D0C7CDA7ECA10BEE85AB92C6B782971DBE85'
$log = Join-Path $appDir 'activity.log'

function Log([string]$message) {
    try {
        New-Item -ItemType Directory -Path $appDir -Force | Out-Null
        Add-Content -LiteralPath $log -Value ('[{0}] {1}' -f (Get-Date -Format s), $message) -Encoding UTF8
    } catch { Write-Verbose ('日志写入失败：' + $_.Exception.Message) }
}
function ProtectAppDir {
    New-Item -ItemType Directory -Path $appDir -Force | Out-Null
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagate = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    foreach ($account in 'S-1-5-18','S-1-5-32-544') {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($account), 'FullControl', $inherit, $propagate, $allow)
        $acl.AddAccessRule($rule)
    }
    $read = [Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-11'), 'ReadAndExecute', $inherit, $propagate, $allow)
    $acl.AddAccessRule($read)
    Set-Acl -LiteralPath $appDir -AclObject $acl
}
function RunningGame {
    return [bool](Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match '^(AzurPromilia.*|AZUPRO_JP_Gamelauncher|launcher)$'
    })
}
function RunningClient {
    return [bool](Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^AzurPromilia' })
}
function SaveState($state) {
    $tmp = $stateFile + '.tmp'
    [IO.File]::WriteAllText($tmp, ($state | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($true))
    Move-Item -LiteralPath $tmp -Destination $stateFile -Force
}
function GetState {
    if (-not (Test-Path -LiteralPath $stateFile -PathType Leaf)) { throw '未找到安装记录。' }
    $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($state.sid -ne $sid -or $state.letter -notmatch '^[D-Z]$' -or $state.sizeMB -lt 640 -or $state.sizeMB -gt 8192) { throw '安装记录无效。' }
    return $state
}
# 计划任务每 5 分钟运行一次；配置类错误重试不会好转，直接暂停。
# 文件占用（共享冲突 32/33）属于临时状态，连续 3 次仍失败才暂停。
function Test-TransientCleanError($errorRecord) {
    $exception = $errorRecord.Exception
    while ($exception.InnerException) { $exception = $exception.InnerException }
    $code = $exception.HResult -band 0xFFFF
    return ($exception -is [IO.IOException] -and $code -in 32, 33)
}
function Pause-CleanTask($state, [string]$reason) {
    $state | Add-Member -NotePropertyName cleanPaused -NotePropertyValue $true -Force
    $state | Add-Member -NotePropertyName cleanPauseReason -NotePropertyValue $reason -Force
    $state | Add-Member -NotePropertyName cleanPausedAt -NotePropertyValue (Get-Date -Format s) -Force
    try { Disable-ScheduledTask -TaskName $cleanTask -ErrorAction Stop | Out-Null }
    catch { Log ('暂停清理任务失败：' + $_.Exception.Message) }
    Log ('自动清理已暂停：' + $reason)
}
function Reset-CleanFailures($state) {
    $changed = ($null -ne $state.cleanFailures) -or $state.cleanPaused
    if (-not $changed) { return }
    $state | Add-Member -NotePropertyName cleanFailures -NotePropertyValue 0 -Force
    $state | Add-Member -NotePropertyName cleanPaused -NotePropertyValue $false -Force
    $state | Add-Member -NotePropertyName cleanPauseReason -NotePropertyValue '' -Force
    $state.PSObject.Properties.Remove('cleanPausedAt')
    if (Get-ScheduledTask -TaskName $cleanTask -ErrorAction SilentlyContinue) {
        try { Enable-ScheduledTask -TaskName $cleanTask -ErrorAction Stop | Out-Null }
        catch { Log ('恢复清理任务失败：' + $_.Exception.Message) }
    }
}
function InvokeImDisk([string]$arguments, [int]$TimeoutSeconds = 20) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $imdisk
    $start.Arguments = $arguments
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        # 两路输出异步读取，避免管道写满后进程卡住；总时长由超时兜底。
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { }
            throw ('ImDisk 命令超过 {0} 秒未返回，已终止：{1}' -f $TimeoutSeconds, $arguments)
        }
        $text = ''
        if ($stdout.Wait(5000)) { $text += $stdout.Result }
        if ($stderr.Wait(5000)) { $text += $stderr.Result }
        return [pscustomobject]@{ExitCode = $process.ExitCode; Output = $text}
    } finally {
        $process.Dispose()
    }
}
function AssertOwnDisk($state) {
    $drive = [IO.DriveInfo]::new($state.letter)
    if (-not $drive.IsReady -or $drive.VolumeLabel -ne 'AzurShaderRAM') { throw '内存盘未就绪或盘符已被其他设备占用。' }
    $info = InvokeImDisk ('-l -m {0}:' -f $state.letter)
    $expected = if ($state.diskType -eq 'dynamic') { 'Proxy' } else { 'Virtual Memory' }
    if ($info.ExitCode -ne 0 -or $info.Output -notmatch $expected -or [math]::Abs($drive.TotalSize - $state.sizeMB * 1MB) -gt 64MB) { throw '内存盘身份或容量不匹配。' }
}
function EnsureDisk($state) {
    $drivePath = $state.letter + ':\'
    if (Test-Path -LiteralPath $drivePath) { AssertOwnDisk $state; return }
    if (-not (Test-Path -LiteralPath $imdisk)) { throw 'ImDisk 未安装。' }
    if ($state.diskType -eq 'dynamic') {
        if (-not (Test-Path -LiteralPath $ramdyn -PathType Leaf) -or (Get-FileHash -LiteralPath $ramdyn).Hash -ne $ramdynHash) { throw '动态内存盘组件缺失或校验失败。' }
        $argsText = '{0}: {1} 10 10 10 0 20 "-p \"/fs:ntfs /q /y /v:AzurShaderRAM\""' -f $state.letter, ($state.sizeMB * 1024)
        $process = Start-Process -FilePath $ramdyn -ArgumentList $argsText -PassThru -WindowStyle Hidden
        $deadline = (Get-Date).AddSeconds(30)
        $ready = $false
        do {
            Start-Sleep -Seconds 1
            $process.Refresh()
            if ($process.HasExited) { throw ('动态内存盘启动失败，退出码：' + $process.ExitCode) }
            if (Test-Path -LiteralPath $drivePath) {
                try { AssertOwnDisk $state; $ready = $true } catch { }
            }
        } while (-not $ready -and (Get-Date) -lt $deadline)
        if (-not $ready) { throw '动态内存盘创建或格式化超时。' }
    } else {
        $out = InvokeImDisk ('-a -t vm -s {0}M -m {1}: -p "/fs:ntfs /q /y /v:AzurShaderRAM"' -f $state.sizeMB, $state.letter)
        if ($out.ExitCode -ne 0) { throw ('内存盘创建失败：' + $out.Output) }
    }
    AssertOwnDisk $state
}
function DetachDisk($state) {
    if (-not (Test-Path -LiteralPath ($state.letter + ':\'))) { return }
    AssertOwnDisk $state
    $driveRoot = $state.letter + ':\'
    $cacheRoot = Join-Path $driveRoot 'AzurShader'
    $unexpected = @(Get-ChildItem -LiteralPath $driveRoot -Force | Where-Object { $_.Name -notin @('AzurShader','System Volume Information') })
    $allowed = @($state.entries | ForEach-Object { Split-Path -Leaf $_.target })
    if (Test-Path -LiteralPath $cacheRoot) {
        if ((Get-Item -LiteralPath $cacheRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '缓存盘目录被联接占用，无法安全卸载。' }
        $unexpected += @(Get-ChildItem -LiteralPath $cacheRoot -Force | Where-Object { $_.Name -notin $allowed -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
    }
    if ($unexpected.Count) { throw '内存盘存在其他文件，无法安全卸载；请先移走这些文件。' }
    $deadline = (Get-Date).AddSeconds(90)
    for ($attempt = 0; $attempt -lt 12 -and (Get-Date) -lt $deadline; $attempt++) {
        $output = InvokeImDisk ('-d -m {0}:' -f $state.letter) 15
        if ($output.ExitCode -eq 0 -and -not (Test-Path -LiteralPath ($state.letter + ':\'))) { return }
        Start-Sleep -Milliseconds 750
    }
    if ($state.diskType -eq 'dynamic' -and -not (RunningGame)) {
        $unexpected = @(Get-ChildItem -LiteralPath $driveRoot -Force | Where-Object { $_.Name -notin @('AzurShader','System Volume Information') })
        if (Test-Path -LiteralPath $cacheRoot) {
            if ((Get-Item -LiteralPath $cacheRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '缓存盘目录被联接占用，无法安全卸载。' }
            $unexpected += @(Get-ChildItem -LiteralPath $cacheRoot -Force | Where-Object { $_.Name -notin $allowed -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
        }
        if (-not $unexpected.Count) {
            $output = InvokeImDisk ('-D -m {0}:' -f $state.letter)
            if ($output.ExitCode -eq 0 -and -not (Test-Path -LiteralPath $driveRoot)) { Log '缓存盘已在空闲状态下强制卸载。'; return }
        }
    }
    throw ('内存盘卸载失败，请关闭占用该盘的程序后重试：' + $output.Output)
}
function EnsureLinks($state) {
    foreach ($entry in $state.entries) {
        $parent = Split-Path -Parent $entry.path
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { throw ('缓存父目录不存在：' + $parent) }
        New-Item -ItemType Directory -Path $entry.target -Force | Out-Null
        $existing = Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue
        if ($existing) {
            if ($existing.LinkType -eq 'Junction' -and $existing.Target -ieq $entry.target) { continue }
            throw ('缓存路径已被占用：' + $entry.path)
        }
        New-Item -ItemType Junction -Path $entry.path -Target $entry.target | Out-Null
    }
}
function PrepareLinks($state) {
    foreach ($entry in $state.entries) {
        $item = Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType -eq 'Junction' -and $item.Target -ieq $entry.target) { continue }
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw ('缓存目录被其他联接占用：' + $entry.path) }
        if (-not $item -and $entry.hadOriginal -and -not (Test-Path -LiteralPath $entry.backup)) { throw ('原缓存备份不存在：' + $entry.backup) }
        if ($item -and (Test-Path -LiteralPath $entry.backup)) { throw ('备份已存在：' + $entry.backup) }
        if ($item) { $entry.hadOriginal = $true }
    }
    SaveState $state
    foreach ($entry in $state.entries) {
        $item = Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue
        if ($item -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { [IO.Directory]::Move($entry.path, $entry.backup) }
    }
    EnsureLinks $state
}
function RestoreLinks($state) {
    foreach ($entry in $state.entries) {
        $item = Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue
        $backupExists = Test-Path -LiteralPath $entry.backup -PathType Container
        if ($item) {
            if ($item.LinkType -ne 'Junction' -or $item.Target -ine $entry.target) {
                if ($entry.hadOriginal -and -not $backupExists -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
                throw ('缓存路径不是本工具的联接：' + $entry.path)
            }
            if ($entry.hadOriginal -and -not $backupExists) { throw ('找不到原缓存备份：' + $entry.backup) }
            [IO.Directory]::Delete($entry.path)
        }
        if ($entry.hadOriginal -and $backupExists) {
            [IO.Directory]::Move($entry.backup, $entry.path)
        } elseif ($entry.hadOriginal) { throw ('找不到原缓存备份：' + $entry.backup) }
    }
}
function RestoreInstallation($state) {
    RestoreLinks $state
    DetachDisk $state
    Unregister-ScheduledTask -TaskName $mountTask -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $cleanTask -Confirm:$false -ErrorAction SilentlyContinue
    if (Get-ScheduledTask -TaskName $mountTask,$cleanTask -ErrorAction SilentlyContinue) { throw '计划任务未能移除，请重试还原。' }
    Remove-Item -LiteralPath $stateFile
    Log '已恢复缓存目录并释放内存盘。'
}
function GetCandidates {
    $relative = @('manjuu\AzurPromilia\ShaderProgramCodeCache','manju\AzurPromilia\ShaderProgramCodeCache','YostarJP\AzurPromiliaJP\ShaderProgramCodeCache')
    foreach ($r in $relative) {
        $path = Join-Path $env:TEMP $r
        if (Test-Path -LiteralPath (Split-Path -Parent $path) -PathType Container) { $path }
    }
    $nexon = Join-Path $env:TEMP 'nexon'
    if (Test-Path -LiteralPath $nexon) {
        Get-ChildItem -LiteralPath $nexon -Directory -Filter 'AzurPromilia*' -ErrorAction Stop | ForEach-Object { Join-Path $_.FullName 'ShaderProgramCodeCache' }
    }
}
function Elevate($nextAction) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $args = @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $PSCommandPath),'-Action',$nextAction,'-CallerSid',$identity)
    if ($nextAction -eq 'Setup') { $args += @('-SizeMB', $SizeMB); if ($Manual) { $args += '-Manual' } }
    $child = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList $args -PassThru
    $child.WaitForExit()
    if ($child.ExitCode -ne 0) { Write-Warning ('操作失败，退出码：' + $child.ExitCode) }
}
try {
    if ($Action -eq 'Menu') {
        do {
            Write-Host '1 安装并迁移   2 查看状态   3 清理空闲缓存   4 还原   5 切换游戏结束后释放   6 手动启动   7 手动释放   0 退出'
            $choice = Read-Host '选择'
            switch ($choice) {
                '1' { $value = Read-Host '容量 MB（默认 1024，范围 1024–8192）'; if ($value) { if (-not [int]::TryParse($value,[ref]$SizeMB)) { Write-Warning '请输入整数。'; break } }; $auto = Read-Host '登录后自动重建？输入 Y 启用，其余为手动'; $Manual = $auto -notmatch '^[Yy]$'; Elevate 'Setup' }
                '2' { & $PSCommandPath -Action Status }
                '3' { & $PSCommandPath -Action Clean -Force }
                '4' { Elevate 'Restore' }
                '5' { Elevate 'ArmRelease' }
                '6' { Elevate 'StartDisk' }
                '7' { Elevate 'StopDisk' }
            }
        } while ($choice -ne '0' -and $null -ne $choice)
        return
    }
    if ($Action -in 'Setup','Restore','ArmRelease','StartDisk','StopDisk') {
        if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw '需要管理员权限。' }
        if ($CallerSid -and $CallerSid -ne $sid) { throw '管理员账户与当前用户不同，请使用同一账户提升权限。' }
        if ($Action -in 'Setup','Restore','StartDisk','StopDisk' -and (RunningGame)) { throw '请先退出游戏及启动器。' }
    }
    if ($Action -eq 'Setup') {
        if ($SizeMB -lt 1024 -or $SizeMB -gt 8192) { throw '容量必须在 1024 至 8192 MB 之间。' }
        if (Test-Path -LiteralPath $stateFile) { throw '已存在安装记录，请先还原。' }
        if (Get-ScheduledTask -TaskName $mountTask,$cleanTask -ErrorAction SilentlyContinue) { throw '计划任务名称已被占用，请检查已有安装。' }
        $paths = @(GetCandidates | Select-Object -Unique)
        if (!$paths.Count) { throw '未检测到游戏缓存父目录，请至少启动游戏一次。' }
        foreach ($path in $paths) {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw ('缓存目录已经是联接，请先还原现有迁移：' + $path) }
            if (Test-Path -LiteralPath ($path + '.azur-ram-backup')) { throw ('备份已存在：' + $path) }
        }
        $letter = @('R','S','T','U','V','W','X','Y','Z','Q','P','O','N','M','L','K','J','I') | Where-Object { -not (Get-PSDrive -Name $_ -ErrorAction SilentlyContinue) -and -not (Test-Path -LiteralPath ($_ + ':\')) } | Select-Object -First 1
        if (!$letter) { throw '没有可用盘符。' }
        ProtectAppDir
        if (-not (Test-Path -LiteralPath $imdisk)) {
            $installer = Join-Path $appDir 'imdiskinst.exe'
            Invoke-WebRequest 'https://static.ltr-data.se/files/imdiskinst.exe' -OutFile $installer -UseBasicParsing
            $signature = Get-AuthenticodeSignature -LiteralPath $installer
            if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'LAGERKVIST TEKNISK') { throw 'ImDisk 安装包签名验证失败。' }
            $env:IMDISK_SILENT_SETUP = '1'
            $proc = Start-Process -FilePath $installer -ArgumentList '-y' -WindowStyle Hidden -Wait -PassThru
            if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $imdisk)) { throw 'ImDisk 安装失败。' }
        }
        Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
        $bundledRamDyn = Join-Path (Split-Path -Parent $PSCommandPath) 'RamDyn.exe'
        if (-not (Test-Path -LiteralPath $bundledRamDyn -PathType Leaf) -or (Get-FileHash -LiteralPath $bundledRamDyn).Hash -ne $ramdynHash) { throw '动态内存盘组件缺失或校验失败。' }
        Copy-Item -LiteralPath $bundledRamDyn -Destination $ramdyn -Force
        $entries = @(); $index = 0
        foreach ($path in $paths) {
            $entries += [pscustomobject]@{path=$path;backup=($path+'.azur-ram-backup');target=($letter+':\AzurShader\'+$index);hadOriginal=[bool](Test-Path -LiteralPath $path)}
            $index++
        }
        $state = [pscustomobject]@{sid=$sid;letter=$letter;sizeMB=$SizeMB;diskType='dynamic';manual=[bool]$Manual;entries=$entries}
        SaveState $state
        EnsureDisk $state
        foreach ($entry in $state.entries) { if ($entry.hadOriginal) { [IO.Directory]::Move($entry.path, $entry.backup) } }
        EnsureLinks $state
        $principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
        $exe = Join-Path $PSHOME 'powershell.exe'
        $mountAction = New-ScheduledTaskAction -Execute $exe -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action Rebuild' -f $installedScript)
        Register-ScheduledTask -TaskName $mountTask -Action $mountAction -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $sid) -Principal $principal -Settings $settings | Out-Null
        if ($Manual) { Disable-ScheduledTask -TaskName $mountTask | Out-Null }
        $cleanAction = New-ScheduledTaskAction -Execute $exe -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action Clean' -f $installedScript)
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
        Register-ScheduledTask -TaskName $cleanTask -Action $cleanAction -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
        Log '安装完成。'; Write-Host ('安装完成，内存盘：' + $letter + ':')
        return
    }
    $state = GetState
    if ($Action -eq 'StartDisk') {
        EnsureDisk $state
        try { PrepareLinks $state } catch { try { RestoreLinks $state } catch { Log ('恢复目录失败：' + $_.Exception.Message) }; throw }
        Write-Host '内存盘已启动。'
        if (-not $NoPause) { Read-Host '按 Enter 返回' | Out-Null }
        return
    }
    if ($Action -eq 'StopDisk') {
        RestoreLinks $state
        DetachDisk $state
        Write-Host '内存盘已释放，配置保留，可再次手动启动。'
        if (-not $NoPause) { Read-Host '按 Enter 返回' | Out-Null }
        return
    }
    if ($Action -eq 'ArmRelease') {
        if ($state.releaseWhenIdle) {
            $state.releaseWhenIdle = $false
            SaveState $state
            Log '已取消游戏结束后自动释放。'
            Write-Host '已取消游戏结束后自动释放。'
            if (-not $NoPause) { Read-Host '按 Enter 返回' | Out-Null }
            return
        }
        if (-not (RunningClient)) { throw '请先启动游戏，再选择游戏结束后释放。' }
        AssertOwnDisk $state
        if (-not (Get-ScheduledTask -TaskName $cleanTask -ErrorAction SilentlyContinue)) { throw '未找到缓存清理任务，请重新安装。' }
        if ($PSCommandPath -ine $installedScript) { Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force }
        $state | Add-Member -NotePropertyName releaseWhenIdle -NotePropertyValue $true -Force
        SaveState $state
        Log '已设置游戏和启动器退出后自动还原并释放。'
        Write-Host '已启用。本局游戏和启动器全部退出后，清理任务将在约 5 分钟内还原目录并释放内存盘。下次需要重新安装。'
        if (-not $NoPause) { Read-Host '按 Enter 返回' | Out-Null }
        return
    }
    if ($Action -eq 'Rebuild') {
        try { if (RunningGame) { throw '游戏或启动器正在运行，已跳过重建。' }; EnsureDisk $state; PrepareLinks $state; Log '登录重建完成。' }
        catch {
            $problem = $_.Exception.Message
            if (-not (RunningGame)) {
                try { RestoreLinks $state; Log '内存盘未就绪，已恢复原缓存目录；请运行还原以完成清理。' }
                catch { Log ('自动恢复目录失败：' + $_.Exception.Message) }
            }
            throw $problem
        }
        return
    }
    if ($Action -eq 'Status') {
        $state | Format-List | Out-Host
        Get-ScheduledTask -TaskName $mountTask,$cleanTask -ErrorAction SilentlyContinue | Select-Object TaskName,State | Format-Table | Out-Host
        if ($state.cleanPaused) {
            Write-Host ('自动清理已暂停：' + $state.cleanPauseReason)
            Write-Host '运行“清理缓存”成功后会自动恢复定时清理。'
        } elseif ([int]$state.cleanFailures -gt 0) {
            Write-Host ('上次清理未完成（连续失败 {0} 次）：{1}' -f $state.cleanFailures, $state.cleanLastError)
        }
        return
    }
    if ($Action -eq 'Clean') {
        if (RunningGame) { if ($Force) { Write-Host '游戏或启动器正在运行，未清理。' }; return }
        try {
            if ($state.releaseWhenIdle) {
                RestoreInstallation $state
                if ($Force) { Write-Host '已恢复原缓存目录并释放内存盘。' }
                return
            }
            if (-not (Test-Path -LiteralPath ($state.letter + ':\'))) {
                Reset-CleanFailures $state
                SaveState $state
                if ($Force) { Write-Host '内存盘未启动。' }
                return
            }
            AssertOwnDisk $state
            $drive = [IO.DriveInfo]::new($state.letter)
            if (-not $Force -and $drive.AvailableFreeSpace -ge 550MB) { return }
            foreach ($entry in $state.entries) {
                $link = Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue
                if (!$link -or $link.LinkType -ne 'Junction' -or $link.Target -ine $entry.target) { throw '联接状态不符，停止清理。' }
                Get-ChildItem -LiteralPath $entry.target -File -Force -ErrorAction Stop | ForEach-Object {
                    if (RunningGame) { throw '检测到游戏启动，停止清理。' }
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                }
            }
            # 本次成功即视为问题已消失，清零计数并恢复被暂停的计划任务。
            Reset-CleanFailures $state
            SaveState $state
            Log '空闲时清理了内存盘缓存。'
            if ($Force) { Write-Host '已清理内存盘缓存文件。' }
            return
        } catch {
            $problem = $_.Exception.Message
            if ($problem -match '检测到游戏启动') { Log ('清理中止：' + $problem); if ($Force) { throw }; return }
            $transient = Test-TransientCleanError $_
            $state | Add-Member -NotePropertyName cleanFailures -NotePropertyValue ([int]$state.cleanFailures + 1) -Force
            $state | Add-Member -NotePropertyName cleanLastError -NotePropertyValue $problem -Force
            if ($transient -and [int]$state.cleanFailures -lt 3) {
                SaveState $state
                Log ('清理遇到文件占用（第 {0} 次），稍后重试：{1}' -f $state.cleanFailures, $problem)
                if ($Force) { Write-Warning ('缓存文件正被占用，请退出游戏和启动器后重试：' + $problem) }
                return
            }
            $reason = if ($transient) { '连续 3 次因文件占用失败：' + $problem } else { '配置检查失败：' + $problem }
            Pause-CleanTask $state $reason
            SaveState $state
            if ($Force) { throw ('自动清理已暂停：' + $reason) }
            return
        }
    }
    if ($Action -eq 'Restore') {
        RestoreInstallation $state
        Write-Host '已恢复原缓存目录。'
    }
} catch {
    if ($Action -eq 'Setup' -and $state -and (Test-Path -LiteralPath $stateFile)) {
        try {
            RestoreLinks $state
            Unregister-ScheduledTask -TaskName $mountTask -Confirm:$false -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $cleanTask -Confirm:$false -ErrorAction SilentlyContinue
            if (Get-ScheduledTask -TaskName $mountTask,$cleanTask -ErrorAction SilentlyContinue) { throw '计划任务未能移除。' }
            DetachDisk $state
            Remove-Item -LiteralPath $stateFile
        } catch { Write-Warning ('自动回退未完成，请保留安装记录并运行还原：' + $_.Exception.Message) }
    }
    Log ('错误：' + $_.Exception.Message)
    Write-Warning $_.Exception.Message
    if ($Action -in 'Setup','Restore','ArmRelease','StartDisk','StopDisk') { if (-not $NoPause) { Read-Host '按 Enter 返回' | Out-Null } }
    exit 1
}

# SIG # Begin signature block
# MIId0wYJKoZIhvcNAQcCoIIdxDCCHcACAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCArC+hO1mngr0s2
# 8SCBbqdwlGZIvqYQQ3ywFV2/8Ow0TKCCF4AwggRCMIICqqADAgECAhAkrpYa0MrH
# uEf6P6t3S1+IMA0GCSqGSIb3DQEBCwUAMDkxNzA1BgNVBAMMLkV4cEdpZnRpYSBB
# enVyIFByb21pbGlhIE9wdGltaXplciBDb2RlIFNpZ25pbmcwHhcNMjYxMTMwMjMz
# ODEzWhcNMjkxMTMwMjM0ODEzWjA5MTcwNQYDVQQDDC5FeHBHaWZ0aWEgQXp1ciBQ
# cm9taWxpYSBPcHRpbWl6ZXIgQ29kZSBTaWduaW5nMIIBojANBgkqhkiG9w0BAQEF
# AAOCAY8AMIIBigKCAYEA8KT4NVMMBUB4gkhxtI8ANkk+rB+Mqce56xdTORHpXMp8
# W5rybaCwA3BFHfd1WIDEQ46jEO8bcMM2hgF8uZEl0+VZ7+VN0SqVHstR7aXvv6s5
# EfUO8yWiQloyCHKHhJtimB2liB+3IysWu16K8pF+Ohz8kN3ZuiVNjQkX2myeTHgN
# ZmuMNNV+68B5hojJsoHNP9bVBq1u4+QPzjFAwLySgPMXPJwmntRCnwrmts48/rJA
# vSKbrtHeASYCGlyUv9WyoJRHH66LDOelkTmIZaMDaKKbCyaEMIQd/y4C5GlDMTbW
# QqRhtTrNLYmeW2iIh1/LZWsOLW45XOsiFVtUet7jdhXXdXP6wYu2FxAsgPZW7xqi
# tLz2kRgDnv+PE+xxAwVl4IUWr3NBZ04Xg3PQFSud9V3dpz50poDgePi900gqw7XV
# W290/5MU2QVoOdFPHrdtL2fIHYOzDb3KvaJOWvyNiXRCqKG2jbVAbu/n+pbHRJYk
# b6xj6msie+4fFfOFsaOdAgMBAAGjRjBEMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUE
# DDAKBggrBgEFBQcDAzAdBgNVHQ4EFgQUJoTZ/dN4TbIHYBhPpxJNQPWFEi0wDQYJ
# KoZIhvcNAQELBQADggGBAHm8UJcyZYj0+El8ZYFsgXQAAMJa/UBXPmoV54AzYZ49
# i6KqfzcJ7lv/VnLgBK2QI1V+6d1MG/dF/Aopx3m4VSl7HObPToko9GXstu/4vTe7
# v2NB+LoteijYUqZ4QpnZaFwt7XOsCTHacXkv1VV2mjhO1IIbMq4W5i2gO3I4PRDb
# aSj04B4dgbVtwoQ/XCU4KEO+L9L/wbzReg5I3XhBU10ZKt+/zStQK78Fb+7nkQxk
# Cp1Zpmr+g19qAeEX3kuHwdRib0MJ7cgfzTMn3WV+ebW0tV4sVJCljA5uy674rVUj
# SkGJDrwSl/rmiGjRzhmABkL4L6xDIJAgixMk0+t/tb8EddjmN3xBCy2LV7XdugDm
# OIL+Yzmq+KaWIxq2gxgjBhkhMHe0j0KMTKOOywtcXPZ0y4XYNicKbqoxouLFuiX0
# 7qsJ30BmyfidG2uhhFb7Chn7mMWkq7Iel96b1fo2PTO7Asei9sqqb787QJzqkL7l
# MwhWJMCeOup41EXo1TV7eDCCBY0wggR1oAMCAQICEA6bGI750C3n79tQ4ghAGFow
# DQYJKoZIhvcNAQEMBQAwZTELMAkGA1UEBhMCVVMxFTATBgNVBAoTDERpZ2lDZXJ0
# IEluYzEZMBcGA1UECxMQd3d3LmRpZ2ljZXJ0LmNvbTEkMCIGA1UEAxMbRGlnaUNl
# cnQgQXNzdXJlZCBJRCBSb290IENBMB4XDTIyMDgwMTAwMDAwMFoXDTMxMTEwOTIz
# NTk1OVowYjELMAkGA1UEBhMCVVMxFTATBgNVBAoTDERpZ2lDZXJ0IEluYzEZMBcG
# A1UECxMQd3d3LmRpZ2ljZXJ0LmNvbTEhMB8GA1UEAxMYRGlnaUNlcnQgVHJ1c3Rl
# ZCBSb290IEc0MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAv+aQc2je
# u+RdSjwwIjBpM+zCpyUuySE98orYWcLhKac9WKt2ms2uexuEDcQwH/MbpDgW61bG
# l20dq7J58soR0uRf1gU8Ug9SH8aeFaV+vp+pVxZZVXKvaJNwwrK6dZlqczKU0RBE
# EC7fgvMHhOZ0O21x4i0MG+4g1ckgHWMpLc7sXk7Ik/ghYZs06wXGXuxbGrzryc/N
# rDRAX7F6Zu53yEioZldXn1RYjgwrt0+nMNlW7sp7XeOtyU9e5TXnMcvak17cjo+A
# 2raRmECQecN4x7axxLVqGDgDEI3Y1DekLgV9iPWCPhCRcKtVgkEy19sEcypukQF8
# IUzUvK4bA3VdeGbZOjFEmjNAvwjXWkmkwuapoGfdpCe8oU85tRFYF/ckXEaPZPfB
# aYh2mHY9WV1CdoeJl2l6SPDgohIbZpp0yt5LHucOY67m1O+SkjqePdwA5EUlibaa
# RBkrfsCUtNJhbesz2cXfSwQAzH0clcOP9yGyshG3u3/y1YxwLEFgqrFjGESVGnZi
# fvaAsPvoZKYz0YkH4b235kOkGLimdwHhD5QMIR2yVCkliWzlDlJRR3S+Jqy2QXXe
# eqxfjT/JvNNBERJb5RBQ6zHFynIWIgnffEx1P2PsIV/EIFFrb7GrhotPwtZFX50g
# /KEexcCPorF+CiaZ9eRpL5gdLfXZqbId5RsCAwEAAaOCATowggE2MA8GA1UdEwEB
# /wQFMAMBAf8wHQYDVR0OBBYEFOzX44LScV1kTN8uZz/nupiuHA9PMB8GA1UdIwQY
# MBaAFEXroq/0ksuCMS1Ri6enIZ3zbcgPMA4GA1UdDwEB/wQEAwIBhjB5BggrBgEF
# BQcBAQRtMGswJAYIKwYBBQUHMAGGGGh0dHA6Ly9vY3NwLmRpZ2ljZXJ0LmNvbTBD
# BggrBgEFBQcwAoY3aHR0cDovL2NhY2VydHMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0
# QXNzdXJlZElEUm9vdENBLmNydDBFBgNVHR8EPjA8MDqgOKA2hjRodHRwOi8vY3Js
# My5kaWdpY2VydC5jb20vRGlnaUNlcnRBc3N1cmVkSURSb290Q0EuY3JsMBEGA1Ud
# IAQKMAgwBgYEVR0gADANBgkqhkiG9w0BAQwFAAOCAQEAcKC/Q1xV5zhfoKN0Gz22
# Ftf3v1cHvZqsoYcs7IVeqRq7IviHGmlUIu2kiHdtvRoU9BNKei8ttzjv9P+Aufih
# 9/Jy3iS8UgPITtAq3votVs/59PesMHqai7Je1M/RQ0SbQyHrlnKhSLSZy51PpwYD
# E3cnRNTnf+hZqPC/Lwum6fI0POz3A8eHqNJMQBk1RmppVLC4oVaO7KTVPeix3P0c
# 2PR3WlxUjG/voVA9/HYJaISfb8rbII01YBwCA8sgsKxYoA5AY8WYIsGyWfVVa88n
# q2x2zm8jLfR+cWojayL/ErhULSd+2DrZ8LaHlv1b0VysGMNNn3O3AamfV6peKOK5
# lDCCBrQwggScoAMCAQICEA3HrFcF/yGZLkBDIgw6SYYwDQYJKoZIhvcNAQELBQAw
# YjELMAkGA1UEBhMCVVMxFTATBgNVBAoTDERpZ2lDZXJ0IEluYzEZMBcGA1UECxMQ
# d3d3LmRpZ2ljZXJ0LmNvbTEhMB8GA1UEAxMYRGlnaUNlcnQgVHJ1c3RlZCBSb290
# IEc0MB4XDTI1MDUwNzAwMDAwMFoXDTM4MDExNDIzNTk1OVowaTELMAkGA1UEBhMC
# VVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMUEwPwYDVQQDEzhEaWdpQ2VydCBU
# cnVzdGVkIEc0IFRpbWVTdGFtcGluZyBSU0E0MDk2IFNIQTI1NiAyMDI1IENBMTCC
# AiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBALR4MdMKmEFyvjxGwBysdduj
# Rmh0tFEXnU2tjQ2UtZmWgyxU7UNqEY81FzJsQqr5G7A6c+Gh/qm8Xi4aPCOo2N8S
# 9SLrC6Kbltqn7SWCWgzbNfiR+2fkHUiljNOqnIVD/gG3SYDEAd4dg2dDGpeZGKe+
# 42DFUF0mR/vtLa4+gKPsYfwEu7EEbkC9+0F2w4QJLVSTEG8yAR2CQWIM1iI5PHg6
# 2IVwxKSpO0XaF9DPfNBKS7Zazch8NF5vp7eaZ2CVNxpqumzTCNSOxm+SAWSuIr21
# Qomb+zzQWKhxKTVVgtmUPAW35xUUFREmDrMxSNlr/NsJyUXzdtFUUt4aS4CEeIY8
# y9IaaGBpPNXKFifinT7zL2gdFpBP9qh8SdLnEut/GcalNeJQ55IuwnKCgs+nrpuQ
# NfVmUB5KlCX3ZA4x5HHKS+rqBvKWxdCyQEEGcbLe1b8Aw4wJkhU1JrPsFfxW1gao
# u30yZ46t4Y9F20HHfIY4/6vHespYMQmUiote8ladjS/nJ0+k6MvqzfpzPDOy5y6g
# qztiT96Fv/9bH7mQyogxG9QEPHrPV6/7umw052AkyiLA6tQbZl1KhBtTasySkuJD
# psZGKdlsjg4u70EwgWbVRSX1Wd4+zoFpp4Ra+MlKM2baoD6x0VR4RjSpWM8o5a6D
# 8bpfm4CLKczsG7ZrIGNTAgMBAAGjggFdMIIBWTASBgNVHRMBAf8ECDAGAQH/AgEA
# MB0GA1UdDgQWBBTvb1NK6eQGfHrK4pBW9i/USezLTjAfBgNVHSMEGDAWgBTs1+OC
# 0nFdZEzfLmc/57qYrhwPTzAOBgNVHQ8BAf8EBAMCAYYwEwYDVR0lBAwwCgYIKwYB
# BQUHAwgwdwYIKwYBBQUHAQEEazBpMCQGCCsGAQUFBzABhhhodHRwOi8vb2NzcC5k
# aWdpY2VydC5jb20wQQYIKwYBBQUHMAKGNWh0dHA6Ly9jYWNlcnRzLmRpZ2ljZXJ0
# LmNvbS9EaWdpQ2VydFRydXN0ZWRSb290RzQuY3J0MEMGA1UdHwQ8MDowOKA2oDSG
# Mmh0dHA6Ly9jcmwzLmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydFRydXN0ZWRSb290RzQu
# Y3JsMCAGA1UdIAQZMBcwCAYGZ4EMAQQCMAsGCWCGSAGG/WwHATANBgkqhkiG9w0B
# AQsFAAOCAgEAF877FoAc/gc9EXZxML2+C8i1NKZ/zdCHxYgaMH9Pw5tcBnPw6O6F
# TGNpoV2V4wzSUGvI9NAzaoQk97frPBtIj+ZLzdp+yXdhOP4hCFATuNT+ReOPK0mC
# efSG+tXqGpYZ3essBS3q8nL2UwM+NMvEuBd/2vmdYxDCvwzJv2sRUoKEfJ+nN57m
# QfQXwcAEGCvRR2qKtntujB71WPYAgwPyWLKu6RnaID/B0ba2H3LUiwDRAXx1Neq9
# ydOal95CHfmTnM4I+ZI2rVQfjXQA1WSjjf4J2a7jLzWGNqNX+DF0SQzHU0pTi4dB
# wp9nEC8EAqoxW6q17r0z0noDjs6+BFo+z7bKSBwZXTRNivYuve3L2oiKNqetRHdq
# fMTCW/NmKLJ9M+MtucVGyOxiDf06VXxyKkOirv6o02OoXN4bFzK0vlNMsvhlqgF2
# puE6FndlENSmE+9JGYxOGLS/D284NHNboDGcmWXfwXRy4kbu4QFhOm0xJuF2EZAO
# k5eCkhSxZON3rGlHqhpB/8MluDezooIs8CVnrpHMiD2wL40mm53+/j7tFaxYKIqL
# 0Q4ssd8xHZnIn/7GELH3IdvG2XlM9q7WP/UwgOkw/HQtyRN62JK4S1C8uw3PdBun
# vAZapsiI5YKdvlarEvf8EA+8hcpSM9LHJmyrxaFtoza2zNaQ9k+5t1wwggbtMIIE
# 1aADAgECAhAIT9wzT35FTtvDD4/5khg1MA0GCSqGSIb3DQEBCwUAMGkxCzAJBgNV
# BAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4RGlnaUNl
# cnQgVHJ1c3RlZCBHNCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYgMjAyNSBD
# QTEwHhcNMjYwODA1MDAwMDAwWhcNMzcxMTA0MjM1OTU5WjBjMQswCQYDVQQGEwJV
# UzEXMBUGA1UEChMORGlnaUNlcnQsIEluYy4xOzA5BgNVBAMTMkRpZ2lDZXJ0IFNI
# QTI1NiBSU0E0MDk2IFRpbWVzdGFtcCBSZXNwb25kZXIgMjAyNiAxMIICIjANBgkq
# hkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAtnum8sn+zUr41JtMZbP9OMYw+HwJDpG5
# xkIu/lqcfNYmMX81YmsUiHLbh9ykpeWBGKTLhYBrAN9Tdg/QEzG32XcObmgIblnr
# 0CoQ3WSAeDZ6nH6X6VkFyYkJw3QBJREwvm4UhLzSxmwPA7cFKRTEOMsmEEj6qJk/
# dqLEAL+oQYuOwE2UuiX1Vnul8YReIyWd4kgLn9gq6LNXM0UplkR6jL/QHxmb6fMo
# GBJYbnaUI7XD6cKDpekK2SVMld4iDbzeHDtOaaxldH5IxuNusQ69nd8/ZXEiB5Hb
# xj3RlK13cX1W4DlFXKdv/CEhM8Cj1vvlmvhNroyPdRGbbpBlgyf8Wdu5N6ByhFwU
# Rn0U6ozlPoxN22v+fviUhP+6DR547OZnpBMWDfei1f5sVGwiiW/KQTWOK97g+4RJ
# pPzPNV4VYMAwO2jM2Aty2QYPVmOQTJm0msuXnJrSbl2gf9JylpkJlWXqk1Q4LJsx
# z+TELoQCZIljbgvTJgoPU2R12ydv8i1UqL/adelA0y7U9Pmmtbze9Xx3rtajC5Sz
# Qd1jgfwAwsa90v9YcSPdmeoyoBBA/27cCL237l5DTYYPDLQ4ON3OLTGWnvRb6jDr
# f/T75gMRfUzSLCBQfBusm9+mSWRlC/Df6S/e9Q8i13CuhzOT2Jx+V/nlbXM4QoBw
# lUAhelwwJT0CAwEAAaOCAZUwggGRMAwGA1UdEwEB/wQCMAAwHQYDVR0OBBYEFBTJ
# Y4owLtRK+26U8+bjQH717M3iMB8GA1UdIwQYMBaAFO9vU0rp5AZ8esrikFb2L9RJ
# 7MtOMA4GA1UdDwEB/wQEAwIHgDAWBgNVHSUBAf8EDDAKBggrBgEFBQcDCDCBlQYI
# KwYBBQUHAQEEgYgwgYUwJAYIKwYBBQUHMAGGGGh0dHA6Ly9vY3NwLmRpZ2ljZXJ0
# LmNvbTBdBggrBgEFBQcwAoZRaHR0cDovL2NhY2VydHMuZGlnaWNlcnQuY29tL0Rp
# Z2lDZXJ0VHJ1c3RlZEc0VGltZVN0YW1waW5nUlNBNDA5NlNIQTI1NjIwMjVDQTEu
# Y3J0MF8GA1UdHwRYMFYwVKBSoFCGTmh0dHA6Ly9jcmwzLmRpZ2ljZXJ0LmNvbS9E
# aWdpQ2VydFRydXN0ZWRHNFRpbWVTdGFtcGluZ1JTQTQwOTZTSEEyNTYyMDI1Q0Ex
# LmNybDAgBgNVHSAEGTAXMAgGBmeBDAEEAjALBglghkgBhv1sBwEwDQYJKoZIhvcN
# AQELBQADggIBAI3FOmEenVIK35msCYB+fShAsWvSYvLBItoNdAgQ2jIqrGsVsluX
# MJU/+mRebBc52s6lbKAvOVPXaizmKkMLLflEEKDZQx4CkS2t8aHPjkXha3hYZ010
# htFa3dhNgmalH5vuWvh3tTCf4frTS7gPtGc4Z/xaPhQ2AB1mR8eEe/WbH0RWHvVI
# l6VwQ3+g5FKNfN2N/DWJkf13w2H+2GfqEfbd35Ww8CvoYBjLNIDTadcPWdgsjsiO
# aK/7EsKJgLjUNIVgvcaFOLLQ/GlrA+0ZHJoFUbOr5SJN8zykPspXIXlpDJY/gqFU
# ZRROeab9GVgmhbdOJcD/63RhxPahFUGbckRONqMe6DYAv6/mOG0pWd3cPStsdcS7
# buj5DyniwRY8yooMH6ptx5vpP/pZzBPBeZD2U4IsthyxB5Jaa8qrOkB5z160TXiM
# 5ADMspZ0TfD9MJoq0tFpFPssKRFhWeEDYPvcUuN7U7lvcdHl4ezQ3NT/7Ffs1sR1
# yh/LRbdZ3B3Vc6q2WmD8mDC0p9kzl2o73iVtS946IkEj7FkRsZGww1teYxERROC7
# 45xrtjvcw9ZyyUjHZWGRIpJeMNsPquCDf0fkyHtB+J4AiNZqCQk23rxh+KbpyMTN
# VKItJ5l92Svl20U9NbqMBOVYl1h54NEYLJq1/xHWFKPNK903zJZA9P2DMYIFqTCC
# BaUCAQEwTTA5MTcwNQYDVQQDDC5FeHBHaWZ0aWEgQXp1ciBQcm9taWxpYSBPcHRp
# bWl6ZXIgQ29kZSBTaWduaW5nAhAkrpYa0MrHuEf6P6t3S1+IMA0GCWCGSAFlAwQC
# AQUAoIGEMBgGCisGAQQBgjcCAQwxCjAIoAKAAKECgAAwGQYJKoZIhvcNAQkDMQwG
# CisGAQQBgjcCAQQwHAYKKwYBBAGCNwIBCzEOMAwGCisGAQQBgjcCARUwLwYJKoZI
# hvcNAQkEMSIEIBgHb2+6HmtrSBHD+qKjSd2q18mO9ERF2uWCchg10rrOMA0GCSqG
# SIb3DQEBAQUABIIBgDZh7Sw9+SZU0mqFdfQcIkTnaBj2U0PzHb8mHHdWoe8hj9W9
# ToOiTvrUygH4hYFviA3UUyBbHfBri8ROjk5gTZczwaaAg2U0W/5nC1Dn0XTRvkzu
# uCc3ucLlvAiqv98g55a0KIEjkdNrZABGJVMrj35s/KgIUHwhees+Q03uas85gZ1Z
# WEaoch/fUZ2EaMhzNc6hw2A7f4lG+tMBjWedbhcquP5hIzc2DAKULzro6ByUUPEj
# I/wY/DOPHyM1y3Q/c13y8U9GTpbFgiAsnlMk3vIX83xCRUe7+9WGQtxzoOYzMd8D
# l5Lk1m29lHTpDtAq3U1IKzDWyKiYYE5KejSL+bVLZYY4hl1xdCKhXp9ez3JFo/3Z
# dBzcZjCAlRVXK3A7xGH3/1zU5dnHV7LS6n/ei0BTRLKJ78tLgk/OTQRb01bijuRc
# xtnmm4n3p1+d60CAi17PmAwRdlVcHrcmM/rKCRqJu6GehHYx59RvtnsEOWfTX1aZ
# NlYlct1DZtx8VvlRIqGCAyYwggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkx
# CzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4
# RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYg
# MjAyNSBDQTECEAhP3DNPfkVO28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkq
# hkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMDMwNzAx
# MTNaMC8GCSqGSIb3DQEJBDEiBCB00aLAvevSaCfI4IDCoUpCxNGlNZ4Ln0hEL8DX
# MLhXqTANBgkqhkiG9w0BAQEFAASCAgAr0zZtjH/491OsGmN4yVLqLA+BYkcYpwEv
# Cv2H2E+KJt+mZuLTy3kT38f7MptvVriqv1BhOi7U6zMrKT781m8MXf15ObtTZp26
# 4ZvxtgQDJJrrKSzsL4YiEg/QsXJe0U5Xd5vUvZ7k/hWxPa8bGv4O7e9ZzAM1+AHL
# HUz61cuHyhr/xV48hdMOIXinYVTdtWFjndwua/xPscBOUbXEIuYeuBRF9j+m4bEv
# AwNjq8JdPSIyAOkRY893frUBWOQSpuhe/Oi816fW11f8c9VFhknmu3p9yEA7ofTV
# 3pVsBG8ly6ci5PgHh8T0rCi28OwwAr8vq+rf2CkrmAd3JXh8gs0PmAOYRVeU5TH+
# STIwfNmblEPOFbjbyTlh0W/Sv3rcGKiXg96cskwU8Vi3ZPw/Lcy+qXS9RwZNbtfE
# 1UALHgMuCk0yDCOv0XNdeqjItj7/et0P+thGTkqsNeYNPrue1ynNeKAh9w8UPnue
# QInE0/evayVDZaV5Og21Zk7jttVvExOrnjelkMDrtX0GNTo8TmxLb9yvGjpeoW/5
# Knwp7DBBXcUZpI8zpL0Q95A3/Uqenlpg1q+rj7D9/jZrNeszv8JFywT0QXQLuYIR
# NPPAz9eChtTxA3nDFNPRh8rxZDpQi/bkZegq5TaIDa8ZR648XCWCnYzGnSNUGrAh
# gfVkjM5i9g==
# SIG # End signature block
