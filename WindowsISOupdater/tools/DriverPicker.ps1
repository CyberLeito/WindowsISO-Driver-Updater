function Show-DriverPicker {
    param([Windows.Forms.Form]$Owner,[object[]]$Items,[string[]]$Excluded,[switch]$IncludeWindows)
    $dialog = [Windows.Forms.Form]::new()
    $dialog.Text = 'Choose drivers'
    $dialog.Icon = $Owner.Icon
    $dialog.StartPosition = 'CenterParent'
    $dialog.ShowInTaskbar = $false
    $dialog.Font = $Owner.Font
    $dialog.AutoScaleMode = 'Dpi'
    $dialog.ClientSize = [Drawing.Size]::new(960,560)
    $dialog.MinimumSize = [Drawing.Size]::new(660,370)
    $dialog.Padding = [Windows.Forms.Padding]::new(16)
    $dialog.BackColor = $Owner.BackColor
    $layout = [Windows.Forms.TableLayoutPanel]::new()
    $layout.Dock = 'Fill'
    $layout.ColumnCount = 1
    $layout.RowCount = 4
    foreach ($height in 27,38,0,48) {
        $row = if ($height) { [Windows.Forms.RowStyle]::new('Absolute',$height) } else { [Windows.Forms.RowStyle]::new('Percent',100) }
        $null = $layout.RowStyles.Add($row)
    }
    $dialog.Controls.Add($layout)
    $hint = [Windows.Forms.Label]::new()
    $hint.Text = 'Search by model, generation or driver type'
    $hint.Dock = 'Fill'
    $layout.Controls.Add($hint,0,0)
    $search = [Windows.Forms.TextBox]::new()
    $search.Dock = 'Fill'
    $layout.Controls.Add($search,0,1)
    $list = [Windows.Forms.CheckedListBox]::new()
    $list.Dock = 'Fill'
    $list.CheckOnClick = $true
    $list.HorizontalScrollbar = $true
    $list.DisplayMember = if ($IncludeWindows) { 'Label' } else { 'SetupLabel' }
    $list.IntegralHeight = $false
    $layout.Controls.Add($list,0,2)
    $buttons = [Windows.Forms.FlowLayoutPanel]::new()
    $buttons.Dock = 'Fill'
    $buttons.FlowDirection = 'RightToLeft'
    $buttons.WrapContents = $false
    $layout.Controls.Add($buttons,0,3)
    foreach ($label in 'Save','Cancel','Select none','Select all') {
        $button = [Windows.Forms.Button]::new()
        $button.Text = $label
        $button.Size = [Drawing.Size]::new(112,34)
        $button.Margin = [Windows.Forms.Padding]::new(4,8,0,0)
        $buttons.Controls.Add($button)
    }
    $save = $buttons.Controls[0]
    $cancel = $buttons.Controls[1]
    $none = $buttons.Controls[2]
    $all = $buttons.Controls[3]
    $cancel.DialogResult = 'Cancel'
    $dialog.CancelButton = $cancel
    $dialog.AcceptButton = $save
    $chosen = @{}
    foreach ($item in $Items) { $chosen[$item.Key] = $item.Key -notin $Excluded }
    $list.Add_ItemCheck({
        param($sender,$eventArgs)
        $chosen[$list.Items[$eventArgs.Index].Key] = $eventArgs.NewValue -eq 'Checked'
    })
    $refresh = {
        $list.BeginUpdate()
        try {
            $list.Items.Clear()
            $query = $search.Text.Trim()
            foreach ($item in $Items) {
                if (-not $IncludeWindows -and -not $item.Setup) { continue }
                if ($item.Search.IndexOf($query,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $null = $list.Items.Add($item,[bool]$chosen[$item.Key])
                }
            }
        } finally { $list.EndUpdate() }
    }
    $search.Add_TextChanged({ & $refresh })
    $all.Add_Click({ for ($i=0; $i -lt $list.Items.Count; $i++) { $list.SetItemChecked($i,$true) } })
    $none.Add_Click({ for ($i=0; $i -lt $list.Items.Count; $i++) { $list.SetItemChecked($i,$false) } })
    $save.Add_Click({
        $selected = @($Items | Where-Object { $chosen[$_.Key] -and $_.Setup })
        if (-not $selected.Count) {
            $hint.Text = 'Select at least one Setup driver before saving.'
            $hint.ForeColor = [Drawing.Color]::Firebrick
            return
        }
        try {
            $disabled = @($Items | Where-Object { -not $chosen[$_.Key] } | ForEach-Object Key)
            Save-ExcludedDrivers -Excluded $disabled
            $dialog.DialogResult = 'OK'
        } catch {
            $hint.Text = $_.Exception.Message
            $hint.ForeColor = [Drawing.Color]::Firebrick
        }
    })
    try {
        & $refresh
        $null = $dialog.ShowDialog($Owner)
    } finally { $dialog.Dispose() }
}
