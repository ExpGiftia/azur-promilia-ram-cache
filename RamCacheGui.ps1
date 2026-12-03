# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
param([switch]$SmokeTest, [string]$CallerSid, [int]$ElevationAttempt = 0)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if ($CallerSid -and $identity.User.Value -ne $CallerSid) { throw '请使用当前 Windows 账户确认管理员权限。' }
$isAdmin = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $SmokeTest -and -not $isAdmin) {
    # 提权后仍未取得管理员权限：就地停止，绝不再次拉起自身。
    if ($ElevationAttempt -ge 1) {
        [Windows.MessageBox]::Show('已以管理员身份重新启动，但仍没有管理员权限，已停止自动提权。请检查安全软件拦截，或右键选择“以管理员身份运行”。','蓝色星原 · 内存盘','OK','Error') | Out-Null
        exit 1
    }
    # 20 秒内同一用户只发起一次提权，避免双击或失败重试叠出多个实例。
    $marker = Join-Path $env:TEMP ('AzurPromiliaRamCache-elevate-' + $identity.User.Value + '.marker')
    $recent = (Test-Path -LiteralPath $marker) -and (((Get-Date) - (Get-Item -LiteralPath $marker).LastWriteTime).TotalSeconds -lt 20)
    if ($recent) {
        [Windows.MessageBox]::Show('内存盘工具正在请求管理员权限，已忽略本次重复启动。','蓝色星原 · 内存盘','OK','Information') | Out-Null
        exit 0
    }
    try { [IO.File]::WriteAllText($marker, (Get-Date -Format s)) } catch { }
    try {
        Start-Process "$PSHOME\powershell.exe" -Verb RunAs -ArgumentList @('-STA','-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',('"{0}"' -f $PSCommandPath),'-CallerSid',$identity.User.Value,'-ElevationAttempt','1') -PassThru | Out-Null
    } catch {
        Remove-Item -LiteralPath $marker -ErrorAction SilentlyContinue
        [Windows.MessageBox]::Show(('无法请求管理员权限：' + $_.Exception.Message),'蓝色星原 · 内存盘','OK','Error') | Out-Null
        exit 1
    }
    return
}
$backend = Join-Path $PSScriptRoot 'RamCache.ps1'
$window = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize" SizeToContent="WidthAndHeight" WindowStartupLocation="CenterScreen" Title="蓝色星原 · 内存盘" FontFamily="Microsoft YaHei UI">
<Window.Resources>
<Style TargetType="Button"><Setter Property="Margin" Value="0,4,8,4"/><Setter Property="Padding" Value="12,8"/><Setter Property="Foreground" Value="{DynamicResource Ink}"/><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button"><Border Name="Shell" Background="{DynamicResource Tile}" BorderBrush="{DynamicResource Edge}" BorderThickness="1" CornerRadius="8" Padding="{TemplateBinding Padding}"><ContentPresenter HorizontalAlignment="Center"/></Border><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Shell" Property="BorderBrush" Value="{DynamicResource Blue}"/></Trigger><Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Shell" Property="BorderBrush" Value="{DynamicResource Blue}"/></Trigger><Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.55"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
</Window.Resources>
<Border Background="{DynamicResource Surface}" BorderBrush="{DynamicResource Edge}" BorderThickness="1" CornerRadius="14" Padding="24"><StackPanel Width="525" TextElement.Foreground="{DynamicResource Ink}">
<DockPanel Name="Header"><StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button Name="Abort" Content="结束任务" Visibility="Collapsed"/><Button Name="Theme"/><Button Name="CloseButton" Content="关闭"/></StackPanel><TextBlock FontSize="21" FontWeight="SemiBold" VerticalAlignment="Center" Text="蓝色星原 · 内存盘"/></DockPanel>
<TextBlock Text="安装设置" Margin="0,18,0,6" FontWeight="SemiBold"/>
<StackPanel Orientation="Horizontal"><TextBlock VerticalAlignment="Center" Text="容量 (MB)"/><TextBox Name="SizeBox" Text="1024" MaxLength="4" Width="65" Margin="8,0,20,0" Padding="5" Background="{DynamicResource Tile}" Foreground="{DynamicResource Ink}" BorderBrush="{DynamicResource Edge}"/><CheckBox Name="Auto" VerticalAlignment="Center" Foreground="{DynamicResource Ink}" Content="登录后自动重建"/></StackPanel>
<WrapPanel Name="Actions" Margin="0,12,0,0"><Button Name="Setup" Foreground="{DynamicResource Blue}" Content="安装并迁移"/><Button Name="Status" Content="查看状态"/><Button Name="StartDisk" Content="手动启动"/><Button Name="StopDisk" Content="手动释放"/><Button Name="Clean" Content="清理缓存"/><Button Name="ArmRelease" Content="切换游戏结束后释放"/><Button Name="Restore" Content="还原并移除配置"/></WrapPanel>
<TextBlock Name="StateText" Foreground="{DynamicResource Blue}" Margin="0,14,0,6" Text="操作详情"/>
<TextBox Name="Details" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Height="126" BorderThickness="0" Padding="9" Background="{DynamicResource Tile}" Foreground="{DynamicResource Ink}"/>
<StackPanel Orientation="Horizontal" Name="ConfirmBar" Visibility="Collapsed"><Button Name="Confirm" Content="确认操作"/><Button Name="Cancel" Content="取消"/></StackPanel>
</StackPanel></Border></Window>
'@)
foreach ($name in 'Theme','Abort','CloseButton','Header','Details','SizeBox','Auto','Actions','StateText','ConfirmBar','Confirm','Cancel') { Set-Variable $name ($window.FindName($name)) }
$modes = @('跟随系统','浅色','深色')
$mode = 0
function Paint {
    $light = (Get-ItemPropertyValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' AppsUseLightTheme -ErrorAction SilentlyContinue) -ne 0
    $dark = $script:mode -eq 2 -or ($script:mode -eq 0 -and -not $light)
    $colors = if ($dark) { '#191C23','#E6E9EF','#262A31','#484D56','#B1D8FF' } else { '#F2F4F2','#212727','#FBFCFB','#D1D9D5','#2B5D92' }
    $keys = 'Surface','Ink','Tile','Edge','Blue'
    for ($i=0; $i -lt $keys.Count; $i++) { $window.Resources[$keys[$i]] = [Windows.Media.BrushConverter]::new().ConvertFromString($colors[$i]) }
    $Theme.Content = $modes[$script:mode]
}
function SetBusy([bool]$busy) {
    $Actions.IsEnabled = $SizeBox.IsEnabled = $Auto.IsEnabled = -not $busy
    $Abort.Visibility = if ($busy) { 'Visible' } else { 'Collapsed' }
}
$timer = [Windows.Threading.DispatcherTimer]::new()
$timer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:started = Get-Date
$script:limitSec = 0
function StopWorker {
    if (-not $script:worker) { return }
    $timer.Stop()
    # taskkill /T 结束整个子进程树，避免 7z、imdisk 等孙进程留在后台。
    $kill = [Diagnostics.ProcessStartInfo]::new('taskkill.exe', ('/T /F /PID ' + $script:worker.Id))
    $kill.UseShellExecute = $false
    $kill.CreateNoWindow = $true
    try { [Diagnostics.Process]::Start($kill).WaitForExit(5000) | Out-Null } catch { }
    try { if (-not $script:worker.HasExited) { $script:worker.Kill() } } catch { }
    try { $script:worker.Dispose() } catch { }
    $script:worker = $null
    $script:stdout = $null
    $script:stderr = $null
    SetBusy $false
}
function RunAction($action) {
    try {
        $script:pending = $null
        $ConfirmBar.Visibility = 'Collapsed'
        $arguments = @('-Action',$action,'-NoPause')
        if ($action -eq 'Setup') {
            $size = 0
            if (-not [int]::TryParse($SizeBox.Text,[ref]$size) -or $size -lt 1024 -or $size -gt 8192) { throw '请输入 1024 至 8192 之间的整数。' }
            $arguments += @('-SizeMB',$size)
            if (-not $Auto.IsChecked) { $arguments += '-Manual' }
        }
        if ($action -eq 'Clean') { $arguments += '-Force' }
        # Only fixed action names and a validated integer enter the child command.
        $command = '[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); & ''' + $backend.Replace("'","''") + ''' ' + ($arguments -join ' ')
        $command = '$ProgressPreference="SilentlyContinue"; ' + $command + ' *>&1 | Out-String -Stream; if ($LASTEXITCODE) { exit $LASTEXITCODE }'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $dispatch = "& ([scriptblock]::Create([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$encoded'))))"
        $info = [Diagnostics.ProcessStartInfo]::new("$PSHOME\powershell.exe",('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' + $dispatch + '"'))
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = $info.StandardErrorEncoding = [Text.Encoding]::UTF8
        $script:worker = [Diagnostics.Process]::Start($info)
        $script:stdout = $worker.StandardOutput.ReadToEndAsync()
        $script:stderr = $worker.StandardError.ReadToEndAsync()
        $script:started = Get-Date
        $script:timedOut = $false
        $script:limitSec = if ($action -eq 'Setup') { 900 } elseif ($action -eq 'Clean') { 600 } else { 300 }
        SetBusy $true
        $StateText.Text = '正在执行 · ' + $window.FindName($action).Content
        $Details.Clear()
        $timer.Start()
    } catch { SetBusy $false; $StateText.Text = '操作未启动'; $Details.Text = $_.Exception.Message }
}
$timer.Add_Tick({
    if (!$worker.HasExited -or !$stdout.IsCompleted -or !$stderr.IsCompleted) {
        $waited = [int]((Get-Date) - $script:started).TotalSeconds
        if ($script:limitSec -gt 0 -and $waited -ge $script:limitSec -and -not $script:timedOut) {
            $script:timedOut = $true
            $StateText.Text = '操作超时 · 可结束任务'
            $Details.Text = ('等待 {0} 秒后仍未完成。可以继续等待，或点“结束任务”强制结束；强制结束可能留下未完成的状态。' -f $waited)
        }
        return
    }
    $timer.Stop()
    $Details.Text = ($stdout.Result + [Environment]::NewLine + $stderr.Result).Trim()
    $StateText.Text = if ($worker.ExitCode -eq 0) { '操作已完成' } else { '操作未完成，请查看详情' }
    $worker.Dispose()
    $script:worker = $null
    $script:stdout = $null
    $script:stderr = $null
    SetBusy $false
})
$prompts = @{Setup='将备份现有缓存目录并迁移到内存盘。'; StopDisk='将恢复原缓存目录，释放内存盘并保留配置。'; Restore='将恢复原目录、释放内存盘并移除计划任务和安装记录。'; ArmRelease='此操作会切换自动释放。启用后，游戏和启动器退出时会还原并移除配置。'; Clean='将清理空闲缓存。若已启用游戏结束后释放，空闲时将执行完整还原。'}
foreach ($button in $Actions.Children) {
    $button.Add_Click({param($sender,$eventArgs)
        $action = $sender.Name
        if ($prompts.ContainsKey($action)) {
            $script:pending = $action
            SetBusy $true
            $StateText.Text = $sender.Content
            $Details.Text = $prompts[$action]
            $ConfirmBar.Visibility = 'Visible'
        } else { RunAction $action }
    })
}
$Confirm.Add_Click({ RunAction $script:pending })
$Cancel.Add_Click({ $script:pending=$null; $ConfirmBar.Visibility='Collapsed'; SetBusy $false; $StateText.Text='已取消'; $Details.Clear() })
$Abort.Add_Click({
    if (-not $script:worker) { return }
    $answer = [Windows.MessageBox]::Show('强制结束后台任务？安装或还原可能停在半途，之后可以重新运行对应操作。','结束任务','YesNo','Warning')
    if ($answer -ne 'Yes') { return }
    StopWorker
    $StateText.Text = '任务已结束'
    $Details.Text = '已强制结束后台任务。若它正在安装或还原，请重新运行对应操作确认状态。'
})
$Theme.Add_Click({ $script:mode=($script:mode+1)%3; Paint })
$CloseButton.Add_Click({ $window.Close() })
$Header.Add_MouseLeftButtonDown({ if ($_.OriginalSource -is [Windows.Controls.TextBlock]) { $window.DragMove() } })
$window.Add_Closing({param($sender,$eventArgs)
    if (-not $script:worker) { return }
    $eventArgs.Cancel = $true
    if ([Windows.MessageBox]::Show('后台任务仍在运行，是否结束任务并关闭？','结束任务','YesNo','Warning') -ne 'Yes') { return }
    StopWorker
    $eventArgs.Cancel = $false
})
$window.Add_Activated({ Paint })
Paint
$Details.Text = '首次使用请选择“安装并迁移”。已安装可查看状态或手动启动。'
try {
    $savedState = Join-Path (Join-Path (Join-Path $env:ProgramData 'AzurPromiliaRamCache') $identity.User.Value) 'state.json'
    if (Test-Path -LiteralPath $savedState -PathType Leaf) {
        $saved = Get-Content -LiteralPath $savedState -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.cleanPaused) {
            $StateText.Text = '自动清理已暂停'
            $Details.Text = ('自动清理多次失败后已暂停：{0}{1}点“清理缓存”可恢复自动清理。' -f $saved.cleanPauseReason, [Environment]::NewLine)
        }
    }
} catch { }
if ($SmokeTest) {
    $window.Show()
    foreach ($script:mode in 0,1,2) { Paint; $window.UpdateLayout() }
    $click = [Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent)
    $window.FindName('Restore').RaiseEvent($click)
    if ($pending -ne 'Restore' -or $ConfirmBar.Visibility -ne 'Visible') { throw '还原确认未显示' }
    $Cancel.RaiseEvent($click)
    if (!$Actions.IsEnabled) { throw '取消后操作不可用' }
    $SizeBox.Text='500'; RunAction 'Setup'
    if (!$Details.Text.Contains('1024') -or $worker) { throw '容量校验失败' }
    RunAction 'Status'
    $deadline=(Get-Date).AddSeconds(20)
    while ($worker -and (Get-Date) -lt $deadline) { $window.Dispatcher.Invoke([Action]{},'Background'); Start-Sleep -Milliseconds 100 }
    if ($worker -or !$Details.Text.Trim()) { throw '无法取得后台状态输出' }
    $window.Close()
    Write-Output ('GUI smoke passed: ' + $Details.Text)
    return
}
[void]$window.ShowDialog()

# SIG # Begin signature block
# MIId0wYJKoZIhvcNAQcCoIIdxDCCHcACAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCB7vZ0GkMbmNXUO
# 71NG4QTtChonMYu4WtN3z7yPVHZ7M6CCF4AwggRCMIICqqADAgECAhAkrpYa0MrH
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
# hvcNAQkEMSIEIFYAqBYOmqYXkdZwArNookgF2c97LwiDTIjyslfCgKYNMA0GCSqG
# SIb3DQEBAQUABIIBgNIJPq0xGk8Z3rhAH/AYYta9wwkc+V2Gu/yctH8ci790ySRw
# oGZKTZlekba1iLXYqs2Ddt1nrDCHPRZtZlcneKrA8cuvnIrlvzAuf+F1lnlhSE0g
# SqLUQOz79tM2LUYzTzPfVzSJaSJ9TVblTRsTxE8wX4m+t9qRo/9ifILg4gCTEGJF
# RM9jLawijJ24dNMvIHImTxoP+BiWi4jddn7Xov/PfKDaaWjsCr+WIF2p6I9UfTeW
# zn0P4UlarA3/1HTi356pdeQwLFjXPiuwYVF+4SPN6yE9MJfy1IdSoioeNeQ4fwOI
# Tb95BOE/bD2oEnP+GM2gVqCC/DQmt09gGwd42zXvRoftOPi0yH85nKQWKxAIqcrX
# Ie6Q1ly4aOl5zDi4dznu50914NopCKCvg1eekD94Oz4jWoAjEXqDEvEb0PLXnZb/
# pK4Ipo6aCXAojHJfhesdjb9qMFeaWEnGTHO56Ke9tAZ3IMevGO9S3YFViBGz5fIg
# p5Brm6l2Evtao1jJbqGCAyYwggMiBgkqhkiG9w0BCQYxggMTMIIDDwIBATB9MGkx
# CzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5jLjFBMD8GA1UEAxM4
# RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1lU3RhbXBpbmcgUlNBNDA5NiBTSEEyNTYg
# MjAyNSBDQTECEAhP3DNPfkVO28MPj/mSGDUwDQYJYIZIAWUDBAIBBQCgaTAYBgkq
# hkiG9w0BCQMxCwYJKoZIhvcNAQcBMBwGCSqGSIb3DQEJBTEPFw0yNjEyMDMwNzAx
# MTNaMC8GCSqGSIb3DQEJBDEiBCDTkk9FkaeLCncZqq8vSsg+GuvksnktfQNIIzYG
# uMbcqTANBgkqhkiG9w0BAQEFAASCAgA4qvcnAT5jYTO9idSOu1GrgR//sPIkwY8M
# uD7A06chW6Ln4Qk9CCi4f/4BbIPX/LUKiLid54dFXt1QOHa/aKVNw5vg/yX8Tz3w
# MX2l8RPCRjED8HY1PP1Cg/pEJ2RFg9d760unH/79TkBuzaC4t6B3i4J1jpNuvon4
# lRM7czZ0W6FAbdqWh0lsJlhVKKEhrKtnkQXUDtdamtBgf0hHjY6p5lmlcxtBHqql
# 7oQGMuSgRkDYh7O/gvk9xsnKcgQR6m8wRgAPaeNSkbnn2EsJTLiCN861fF/K82bg
# S6sC8QxzNjbZT4ujGwfQLnj5DMqyY4NACdyBk6LzjvCtVjCeRWY1jMEoYc3wYEiQ
# es6Kk8KO8cvUAmBSIZdP7OE57b7qA/U322hDorsvloTu+1mNkq6FN4hkiQgm/Hzg
# nxmzFKneWmMG9Zf9GmuEpT6wMAm66SuKNS/75ueCfd3fIOiqy236BnjNUjr61eGj
# XUF+l389Kl82Xy5vHaqhTRsZ5UIh6quHH4mlaQ1g/buAHEJB8nUNYtFustZp5809
# equxA1/NO9NoKPBfj2SYcofeKAxc45wVpRyLcVYFeOUIAe8u1Em8e9bh5AwG/jOA
# 2LXVvNovIgLwOJ6GSJYEScLlQGu6Nuxg0d8mYz0/u8+F6pJCy+O60oDXkd746ZOb
# i7cngzMcng==
# SIG # End signature block
