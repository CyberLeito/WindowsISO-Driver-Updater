function Show-UpdateWindow {
    param([string]$Worker,[hashtable]$Options,[string]$Mode,[timespan]$ElapsedBefore=[timespan]::Zero)
    # A hidden PowerShell host can also hide the first WinForms window.
    # Show only our form explicitly after Windows has processed the startup style.
    if (-not ('IsoUpdater.Window' -as [type])) {
        Add-Type -Namespace IsoUpdater -Name Window -MemberDefinition @'
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern bool ShowWindow(System.IntPtr handle, int command);
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern bool IsWindowVisible(System.IntPtr handle);
        [System.Runtime.InteropServices.DllImport("shell32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
        public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
        [System.Runtime.InteropServices.DllImport("shell32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
        public static extern uint ExtractIconEx(string fileName, int index, System.IntPtr[] large, System.IntPtr[] small, uint count);
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern bool DestroyIcon(System.IntPtr handle);
'@
    }
    # Give the updater its own taskbar identity and use the drive-to-disc icon.
    $null = [IsoUpdater.Window]::SetCurrentProcessExplicitAppUserModelID('WinIsoDriverFix.Updater')
    $appIcon = $null
    $handles = [IntPtr[]]::new(1)
    $shell = Join-Path ([Environment]::SystemDirectory) 'shell32.dll'
    if ([IsoUpdater.Window]::ExtractIconEx($shell,78,$handles,$null,1) -eq 1 -and $handles[0] -ne [IntPtr]::Zero) {
        try { $appIcon = [Drawing.Icon]::FromHandle($handles[0]).Clone() }
        finally { $null = [IsoUpdater.Window]::DestroyIcon($handles[0]) }
    }
    $events = [Collections.Concurrent.ConcurrentQueue[object]]::new()
    $engine = [PowerShell]::Create()
    $state = @{Mode=$Mode; Catalog=@(); Excluded=@(); Detected=[Collections.Generic.List[string]]::new()}
    $clock = [Diagnostics.Stopwatch]::new()
    $form = [Windows.Forms.Form]::new()
    $form.Text = 'Windows ISO updater'
    $form.ShowInTaskbar = $true
    $form.ShowIcon = $true
    if ($appIcon) { $form.Icon = $appIcon }
    $form.StartPosition = 'CenterScreen'
    $form.AutoScaleMode = 'Dpi'
    $form.ClientSize = [Drawing.Size]::new(960,672)
    $form.MinimumSize = [Drawing.Size]::new(850,530)
    $form.BackColor = [Drawing.Color]::FromArgb(245,248,252)
    $form.Font = [Drawing.Font]::new('Segoe UI',10)
    $form.Padding = [Windows.Forms.Padding]::new(24,16,24,16)
    $ink = [Drawing.Color]::FromArgb(22,40,62)
    $muted = [Drawing.Color]::FromArgb(77,96,116)
    $accent = [Drawing.Color]::FromArgb(0,104,111)
    $layout = [Windows.Forms.TableLayoutPanel]::new()
    $layout.Dock = 'Fill'
    $layout.ColumnCount = 1
    $layout.RowCount = 10
    $layout.Margin = [Windows.Forms.Padding]::new(0)
    foreach ($height in 44,26,22,48,44,28,0,54,20,22) {
        if ($height) { $row = [Windows.Forms.RowStyle]::new('Absolute',$height) }
        else { $row = [Windows.Forms.RowStyle]::new('Percent',100) }
        $null = $layout.RowStyles.Add($row)
    }
    $form.Controls.Add($layout)
    function New-Label([string]$Text,[int]$Size,[Drawing.Color]$Color,[bool]$Bold=$false) {
        $label = [Windows.Forms.Label]::new()
        $label.Dock = 'Fill'
        $label.AutoEllipsis = $true
        $label.TextAlign = 'MiddleLeft'
        $label.Margin = [Windows.Forms.Padding]::new(0)
        $label.ForeColor = $Color
        $label.Text = $Text
        $style = if ($Bold) { 'Bold' } else { 'Regular' }
        $label.Font = [Drawing.Font]::new('Segoe UI',$Size,[Drawing.FontStyle]$style)
        return $label
    }
    $header = [Windows.Forms.TableLayoutPanel]::new()
    $header.Dock = 'Fill'
    $header.ColumnCount = 2
    $header.Margin = [Windows.Forms.Padding]::new(0)
    $null = $header.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent',100))
    $null = $header.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Absolute',200))
    $title = switch ($Mode) {
        'Review' {'Review Windows ISO'}
        'Drivers' {'Verify driver packages'}
        'Cleanup' {'Compress drivers'}
        'Monitor' {'Windows 11 Pro ISO build'}
        default {'Update Windows 11 ISO'}
    }
    $heading = New-Label $title 17 $ink $true
    $elapsed = New-Label 'Elapsed  00:00:00' 11 $muted
    $elapsed.TextAlign = 'MiddleRight'
    $header.Controls.Add($heading,0,0)
    $header.Controls.Add($elapsed,1,0)
    $layout.Controls.Add($header,0,0)
    $overallText = New-Label 'Overall progress   0%' 10 $accent $true
    $layout.Controls.Add($overallText,0,1)
    $overallBar = [Windows.Forms.ProgressBar]::new()
    $overallBar.Dock = 'Fill'
    $overallBar.Margin = [Windows.Forms.Padding]::new(0,3,0,5)
    $overallBar.Style = 'Continuous'
    $layout.Controls.Add($overallBar,0,2)
    $description = New-Label 'Preparing the update' 11 $ink
    $layout.Controls.Add($description,0,3)
    $logHeading = New-Label 'Activity log' 10 $muted $true
    $layout.Controls.Add($logHeading,0,5)
    $actions = [Windows.Forms.TableLayoutPanel]::new()
    $actions.ColumnCount = 4
    $actions.Dock = 'Fill'
    $actions.Margin = [Windows.Forms.Padding]::new(0)
    $null = $actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent',100))
    foreach ($width in 112,150,172) {
        $null = $actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Absolute',$width))
    }
    $layout.Controls.Add($actions,0,4)
    if ($Mode -ne 'Build') { $layout.RowStyles[4].Height = 0 }
    $includeWindows = [Windows.Forms.CheckBox]::new()
    $includeWindows.Text = 'Add drivers to Windows 11 Pro (install.wim)'
    $includeWindows.ForeColor = $ink
    $includeWindows.Dock = 'Fill'
    $includeWindows.Margin = [Windows.Forms.Padding]::new(0)
    $includeWindows.Checked = $Options.ContainsKey('IncludeWindowsDrivers') -and $Options.IncludeWindowsDrivers
    $actions.Controls.Add($includeWindows,0,0)
    foreach ($caption in 'Select ISO','Choose drivers','Compress Drivers') {
        $button = [Windows.Forms.Button]::new()
        $button.Text = $caption
        $button.Dock = 'Fill'
        $button.Margin = [Windows.Forms.Padding]::new(6,3,0,5)
        $button.Enabled = $false
        $actions.Controls.Add($button)
    }
    $chooseIso = $actions.Controls[1]
    $chooseDrivers = $actions.Controls[2]
    $compress = $actions.Controls[3]
    $log = [Windows.Forms.TextBox]::new()
    $log.Multiline = $true
    $log.MaxLength = 0
    $log.Dock = 'Fill'
    $log.Margin = [Windows.Forms.Padding]::new(0)
    $log.ReadOnly = $true
    $log.BackColor = [Drawing.Color]::FromArgb(22,35,51)
    $log.ForeColor = [Drawing.Color]::FromArgb(222,230,240)
    $log.Font = [Drawing.Font]::new('Consolas',10)
    $log.BorderStyle = 'FixedSingle'
    $log.ScrollBars = 'Vertical'
    $log.WordWrap = $true
    $layout.Controls.Add($log,0,6)
    $footer = [Windows.Forms.TableLayoutPanel]::new()
    $footer.ColumnCount = 4
    $footer.Dock = 'Fill'
    $footer.Margin = [Windows.Forms.Padding]::new(0)
    $null = $footer.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent',100))
    $null = $footer.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Absolute',125))
    $null = $footer.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Absolute',0))
    $null = $footer.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Absolute',90))
    $stepText = New-Label 'Current step' 10 $muted $true
    $openLogs = [Windows.Forms.Button]::new()
    $openLogs.Text = 'Open logs'
    $openLogs.Dock = 'Fill'
    $openLogs.Margin = [Windows.Forms.Padding]::new(0,10,8,8)
    $openLogs.Enabled = $false
    $openFolder = [Windows.Forms.Button]::new()
    $openFolder.Text = 'Open Folder'
    $openFolder.Dock = 'Fill'
    $openFolder.Margin = [Windows.Forms.Padding]::new(0,10,8,8)
    $openFolder.Visible = $false
    $openFolder.Enabled = $false
    $ok = [Windows.Forms.Button]::new()
    $ok.Text = 'OK'
    $ok.Dock = 'Fill'
    $ok.Margin = [Windows.Forms.Padding]::new(0,10,0,8)
    $ok.Enabled = $false
    $ok.BackColor = $accent
    $ok.ForeColor = [Drawing.Color]::White
    $ok.FlatStyle = 'Flat'
    $ok.FlatAppearance.BorderSize = 0
    $footer.Controls.Add($stepText,0,0)
    $footer.Controls.Add($openLogs,1,0)
    $footer.Controls.Add($openFolder,2,0)
    $footer.Controls.Add($ok,3,0)
    $layout.Controls.Add($footer,0,7)
    $stepBar = [Windows.Forms.ProgressBar]::new()
    $stepBar.Dock = 'Fill'
    $stepBar.Margin = [Windows.Forms.Padding]::new(0,2,0,4)
    $stepBar.Style = 'Marquee'
    $layout.Controls.Add($stepBar,0,8)
    $layout.Controls.Add((New-Label 'iXploid 2026' 9 $muted),0,9)
    $form.AcceptButton = $ok
    $updateReady = {
        $available = @($state.Catalog | Where-Object { $_.Setup -or $includeWindows.Checked })
        $count = @($available | Where-Object { $_.Key -notin $state.Excluded }).Count
        $stepText.Text = "$count of $($available.Count) driver families selected"
        $ok.Enabled = $Options.ContainsKey('IsoPath')
        $description.Text = if ($ok.Enabled) { "Source ISO   $([IO.Path]::GetFileName($Options.IsoPath))" } else { 'Select a Windows 11 ISO to start.' }
    }
    $startTask = {
        param([string]$operation,[hashtable]$parameters)
        $state.Mode = $operation
        $state.Skipped = 0
        $state.Detected.Clear()
        $chooseIso.Enabled = $false
        $chooseDrivers.Enabled = $false
        $compress.Enabled = $false
        $includeWindows.Enabled = $false
        $ok.Enabled = $false
        $ok.Text = 'OK'
        $openLogs.Enabled = $false
        $openFolder.Visible = $false
        $openFolder.Tag = $null
        $footer.ColumnStyles[2].Width = 0
        $description.ForeColor = $ink
        $description.Text = 'Preparing the operation'
        $stepText.Text = 'Current step'
        $overallText.Text = 'Overall progress   0%'
        $overallBar.Value = 0
        $stepBar.Value = 0
        $stepBar.Style = 'Marquee'
        $engine.Commands.Clear()
        $engine.Streams.ClearStreams()
        $null = $engine.AddCommand($Worker).AddParameter('Events',$events).AddParameters($parameters)
        $clock.Restart()
        $form.Tag = $engine.BeginInvoke()
        $timer.Start()
    }
    $chooseIso.Add_Click({
        $picker = [Windows.Forms.OpenFileDialog]::new()
        try {
            $picker.Title = 'Select a Windows 11 x64 ISO'
            $picker.Filter = 'Windows ISO (*.iso)|*.iso'
            $picker.InitialDirectory = Join-Path $project 'ISO'
            if ($picker.ShowDialog($form) -eq 'OK') {
                $Options.IsoPath = $picker.FileName
                & $updateReady
            }
        } finally { $picker.Dispose() }
    })
    $includeWindows.Add_CheckedChanged({ if ($state.Mode -eq 'Ready') { & $updateReady } })
    $chooseDrivers.Add_Click({
        Show-DriverPicker -Owner $form -Items $state.Catalog -Excluded $state.Excluded -IncludeWindows:$includeWindows.Checked
        $state.Excluded = @(Get-ExcludedDrivers)
        & $updateReady
    })
    $compress.Add_Click({ & $startTask 'Cleanup' @{Cleanup=$true} })
    $ok.Add_Click({
        if ($state.Mode -ne 'Ready') { $form.Close(); return }
        $Options.IncludeWindowsDrivers = $includeWindows.Checked
        & $startTask 'Build' $Options
    })
    $openFolder.Add_Click({
        try {
            $path = [string]$openFolder.Tag
            if (-not [IO.File]::Exists($path)) { throw "The ISO is no longer at $path" }
            Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('/select,"' + $path + '"')
        } catch {
            $log.AppendText($_.Exception.Message + [Environment]::NewLine)
            $log.ScrollToCaret()
        }
    })
    $openLogs.Add_Click({
        $launch = [Diagnostics.ProcessStartInfo]::new([string]$openLogs.Tag)
        $launch.UseShellExecute = $true
        [Diagnostics.Process]::Start($launch) | Out-Null
    })
    $form.Add_FormClosing({
        param($sender,$eventArgs)
        if ($Mode -ne 'Monitor' -and $form.Tag -and -not $ok.Enabled) {
            $eventArgs.Cancel = $true
            $log.AppendText('The window can close after the current operation finishes.' + [Environment]::NewLine)
        }
    })
    $timer = [Windows.Forms.Timer]::new()
    $timer.Interval = 100
    $form.Add_Load({ $timer.Start() })
    $form.Add_Shown({ $form.Activate() })
    $timer.Tag = 'Show'
    $timer.Add_Tick({
        if ($timer.Tag -eq 'Show') {
            $timer.Tag = $null
            if (-not [IsoUpdater.Window]::IsWindowVisible($form.Handle)) {
                $null = [IsoUpdater.Window]::ShowWindow($form.Handle,5)
                $form.Activate()
            }
        }
        if (-not $form.Tag) { return }
        $elapsed.Text = 'Elapsed  ' + ($ElapsedBefore + $clock.Elapsed).ToString('hh\:mm\:ss')
        $message = $null
        $count = 0
        while ($count -lt 150 -and $events.TryDequeue([ref]$message)) {
            $count++
            switch ($message.Kind) {
                'Log' {
                    $follow = $log.SelectionStart + $log.SelectionLength -ge $log.TextLength
                    $start = $log.SelectionStart
                    $length = $log.SelectionLength
                    $displayLine = $message.Text -replace '^\[\d{4}-\d{2}-(\d{2} \d{2}:\d{2}:\d{2})\] \[\+\d{2}:\d{2}:\d{2}\]', '[$1]'
                    $log.AppendText($displayLine + [Environment]::NewLine)
                    if ($follow) { $log.ScrollToCaret() } else { $log.Select($start,$length) }
                }
                'Folder' {
                    $openLogs.Tag = $message.Path
                    $openLogs.Enabled = $true
                }
                'Output' {
                    $openFolder.Tag = $message.Path
                    $state.Skipped = [int]$message.Skipped
                }
                'Detected' { $state.Detected.Add($message.Text) }
                'Catalog' {
                    $state.Catalog = $message.Items
                    $state.Excluded = $message.Excluded
                }
                'Duration' { $elapsed.Tag = $message.Text }
                'Progress' {
                    $description.Text = $message.Text
                    $overallBar.Value = $message.Overall
                    $overallText.Text = "Overall progress   $($message.Overall)%"
                    if ($message.Percent -lt 0) {
                        if ($stepBar.Style -ne 'Marquee') { $stepBar.Style = 'Marquee' }
                        $stepText.Text = 'Current step   In progress'
                    } else {
                        if ($stepBar.Style -ne 'Continuous') { $stepBar.Style = 'Continuous' }
                        $stepBar.Value = $message.Percent
                        $stepText.Text = "Current step   $($message.Percent)%"
                    }
                }
            }
        }
        if ($form.Tag.IsCompleted -and $events.IsEmpty) {
            $timer.Stop()
            $clock.Stop()
            $duration = ($ElapsedBefore + $clock.Elapsed).ToString('hh\:mm\:ss')
            if ($elapsed.Tag) { $duration = $elapsed.Tag }
            $elapsed.Text = "Elapsed  $duration"
            $stepBar.Style = 'Continuous'
            try {
                $null = $engine.EndInvoke($form.Tag)
                if ($engine.HadErrors) { throw $engine.Streams.Error[0].Exception }
                if ($state.Detected.Count) {
                    $summary = ($state.Detected | Select-Object -First 8) -join [Environment]::NewLine
                    if ($state.Detected.Count -gt 8) { $summary += [Environment]::NewLine + 'See the activity log for the full list.' }
                    $null = [Windows.Forms.MessageBox]::Show($form,$summary,'Drivers detected','OK','Information')
                }
                $overallBar.Value = 100
                $stepBar.Value = 100
                $overallText.Text = 'Overall progress   100%'
                $stepText.Text = 'Current step   Complete'
                $description.ForeColor = $accent
                if ($state.Mode -eq 'Prepare') {
                    $state.Mode = 'Ready'
                    $form.Tag = $null
                    $overallBar.Value = 0
                    $overallText.Text = 'Overall progress   0%'
                    $stepBar.Value = 0
                    $elapsed.Text = 'Elapsed  00:00:00'
                    $description.ForeColor = $ink
                    $chooseIso.Enabled = $true
                    $chooseDrivers.Enabled = $true
                    $compress.Enabled = $true
                    $includeWindows.Enabled = $true
                    $ok.Text = 'Start'
                    & $updateReady
                    $log.ScrollToCaret()
                    return
                }
                $result = switch ($state.Mode) {
                    'Review' {'ISO review completed'}
                    'Drivers' {'Driver verification completed'}
                    'Cleanup' {'Drivers compressed'}
                    default {'ISO build completed'}
                }
                $description.Text = "$result in $duration."
                if ($state.Skipped) {
                    $description.ForeColor = [Drawing.Color]::DarkGoldenrod
                    $description.Text += " $($state.Skipped) driver additions skipped. See the activity log."
                }
                if ($openFolder.Tag -and [IO.File]::Exists([string]$openFolder.Tag)) {
                    $footer.ColumnStyles[2].Width = 135
                    $openFolder.Enabled = $true
                    $openFolder.Visible = $true
                }
            } catch {
                $stepText.Text = 'Current step   Failed'
                $description.ForeColor = [Drawing.Color]::Firebrick
                $description.Text = "Stopped after $duration. See the activity log for details."
                $log.AppendText($_.Exception.Message + [Environment]::NewLine)
            }
            $log.AppendText($description.Text + [Environment]::NewLine)
            $log.ScrollToCaret()
            if ($Mode -eq 'Build' -and $state.Mode -eq 'Build') { $compress.Enabled = $true }
            $ok.Enabled = $true
            $ok.Focus() | Out-Null
        }
    })
    try {
        if ($Mode -eq 'Build') {
            & $startTask 'Prepare' @{Prepare=$true}
        } else {
            & $startTask $Mode $Options
        }
        $null = $form.ShowDialog()
    } finally {
        $timer.Dispose()
        if ($Mode -eq 'Monitor' -and $form.Tag -and -not $form.Tag.IsCompleted) { $engine.Stop() }
        $engine.Dispose()
        $form.Dispose()
        if ($appIcon) { $appIcon.Dispose() }
    }
}
