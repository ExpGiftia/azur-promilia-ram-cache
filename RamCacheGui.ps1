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
# MIIHbwYJKoZIhvcNAQcCoIIHYDCCB1wCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBaarepf2QmkUIB
# xWbcijBJ5/O+MFYylVjZ2OTqCBidgaCCBEYwggRCMIICqqADAgECAhAkrpYa0MrH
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
# MwhWJMCeOup41EXo1TV7eDGCAn8wggJ7AgEBME0wOTE3MDUGA1UEAwwuRXhwR2lm
# dGlhIEF6dXIgUHJvbWlsaWEgT3B0aW1pemVyIENvZGUgU2lnbmluZwIQJK6WGtDK
# x7hH+j+rd0tfiDANBglghkgBZQMEAgEFAKCBhDAYBgorBgEEAYI3AgEMMQowCKAC
# gAChAoAAMBkGCSqGSIb3DQEJAzEMBgorBgEEAYI3AgEEMBwGCisGAQQBgjcCAQsx
# DjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3DQEJBDEiBCCpS27Q211OXs1pZPosflp9
# MiutfIU5zrToYiNNCu4FwDANBgkqhkiG9w0BAQEFAASCAYB614QDLJAE9mYXV7rc
# OE4IsAy3wnIuY4AblpGbMYdq6AzY3XqWnDcVNSO3a67BgVydfc7iCFla2oXN3NGR
# qRr0kZMx2UK0UWVbbtHem4eIR43AzIe8zbz+g/ZbzNemTSmGYLR6gJT8iajA7EkJ
# LPC2NxJBoQiLQ6uL/QnJRLfDDaQ6+qF9IUtA+sRwwrfcEbiLoRme/Fr74WowUeqp
# pvuxK00koH5eRbj0HQa2nAoJSeJs9oVXZ1l0bzkzKtqdjPHrXVAv7L8MwGdS9IRX
# Cd//Shk0ZuJt0D4bqIi7q2S0BGNs4/q1GmvC75nFzNZ+9WvNumjR0GFVD6YH/my/
# OeypB3Nf3FrbZfhLtsWOGWciGTYqjeKjCJQPuXDgRYjGzWmit5Su+Nh8BFfjx0/h
# lDYS9X0XgPFF8fqmKp6aNi/guAm2sCGj+J6mXRLG7WM6gy3rMA05AkBs4Hj5qIp4
# njXxMniZNWm28ZlLJl8gc6+Ad82a3LAtJqKPw6VW9dBv24M=
# SIG # End signature block
