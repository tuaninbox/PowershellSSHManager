# Device Management Script
# Author: Tuan Hoang
# Version: 0.1

############# Read-Config ###############
function Read-Config {
    get-content DevMgmt.ini | foreach-object {
        $iniData = @{}
        $iniData[$_.split('=')[0]] = $_.split('=')[1]
        $iniData
    }

    $iniData.certname
}
Function Parse-IniFile ($file) {
    $ini = @{}
  
    # Create a default section if none exist in the file. Like a java prop file.
    $section = "NO_SECTION"
    $ini[$section] = @{}
    if (-not(Test-Path $file)) {
        Write-Host "Configuration file" $file "does not existed"
        Exit
    }
    switch -regex -file $file {
      "^\[(.+)\]$" {
        $section = $matches[1].Trim()
        $ini[$section] = @{}
      }
      "^\s*([^#].+?)\s*=\s*(.*)" {
        $name,$value = $matches[1..2]
        # skip comments that start with semicolon:
        if (!($name.StartsWith(";"))) {
          $ini[$section][$name] = $value.Trim()
        }
      }
    }
    return $ini
  }
  
function Get-SessionCredential {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$CredentialName
    )

    if ([string]::IsNullOrWhiteSpace($CredentialName)) {
        throw "Credential name cannot be empty"
    }

    if ($script:CredentialCache.ContainsKey($CredentialName)) {
        return $script:CredentialCache[$CredentialName]
    }

    $availableCredNames = @($devices | ForEach-Object { $_.Cred } | Where-Object { $_ -and $_.Trim() } | Select-Object -Unique)
    if ($availableCredNames.Count -eq 0) {
        $availableCredNames = @($CredentialName)
    }

    $selectedCredName = $CredentialName
    if ($availableCredNames.Count -gt 1) {
        Write-Host "Credential '$CredentialName' is not loaded in memory. Choose a credential name to cache for this session:"
        for ($i = 0; $i -lt $availableCredNames.Count; $i++) {
            Write-Host ("[{0}] {1}" -f ($i + 1), $availableCredNames[$i])
        }

        $choice = Read-Host "Enter credential name or number [default: $CredentialName]"
        if (-not [string]::IsNullOrWhiteSpace($choice)) {
            if ($choice -match '^\d+$') {
                $index = [int]$choice - 1
                if ($index -ge 0 -and $index -lt $availableCredNames.Count) {
                    $selectedCredName = $availableCredNames[$index]
                }
            }
            else {
                $selectedCredName = $choice
            }
        }
    }

    Write-Host "Enter credentials for '$selectedCredName'"
    $username = Read-Host "Username"
    $securePassword = Read-Host "Password" -AsSecureString
    $password = [System.Net.NetworkCredential]::new(
        [string]::Empty,
        $securePassword
    ).Password

    $sessionCredential = [pscustomobject]@{
        Name = $selectedCredName
        Username = $username
        Password = $password
    }

    $script:CredentialCache[$selectedCredName] = $sessionCredential
    return $sessionCredential
}

############# Menu #########################
function Print-Menu1 {
    [CmdletBinding()]
    param(
        [Parameter()]
        $Data
    )
    
    Clear
    Write-Host "####################### DEVICE MANAGEMENT #######################"
    $Data | foreach {
        Write-Host $_.No"." $_.Name, $_.Description, $_.IP
    }
    Write-Host "-----------------------------------------------------------------"
    Write-Host "A . Add Credential"
    Write-Host "V . View Credential"
    Write-Host "R . Remove Credential"
    Write-Host "Q . Quit"
    Write-Host "#################################################################"
    Write-Host
    $r=Read-Host "Select an option"
    return $r
}

function Format-MenuCell {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$Text,

        [Parameter()]
        [int]$Width
    )

    if ($null -eq $Text) { $Text = "" }
    $textValue = [string]$Text
    if ($textValue.Length -ge $Width) {
        return $textValue.Substring(0, $Width)
    }

    return $textValue.PadRight($Width)
}

function Get-NagiosDevicesToFile {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$ApiUrl = $nagiosApiUrl,

        [Parameter()]
        [string]$ApiUser = $nagiosApiUser,

        [Parameter()]
        [string]$ApiPassword = $nagiosApiPassword,

        [Parameter()]
        [string]$ApiToken = $nagiosApiToken,

        [Parameter()]
        [string]$ApiAuthType = $nagiosApiAuthType,

        [Parameter()]
        [int]$TimeoutSeconds = $nagiosApiTimeout,

        [Parameter()]
        [string[]]$ExcludePatterns = $nagiosExcludePatterns,

        [Parameter()]
        [string[]]$HostGroups = $nagiosHostGroups,

        [Parameter()]
        [string]$OutputFile = $nagiosOutputFile
    )

    if ([string]::IsNullOrWhiteSpace($ApiUrl)) {
        throw "nagios_api_url is not configured in devmgmt.ini"
    }

    $requestParams = @{
        Uri = $ApiUrl
        Method = 'Get'
        TimeoutSec = $TimeoutSeconds
    }

    $headers = @{}
    if ($ApiAuthType -eq 'token' -and -not [string]::IsNullOrWhiteSpace($ApiToken)) {
        $headers['Authorization'] = "Bearer $ApiToken"
    }
    elseif ($ApiAuthType -eq 'apikey' -and -not [string]::IsNullOrWhiteSpace($ApiToken)) {
        $headers['X-Api-Key'] = $ApiToken
    }
    elseif (-not [string]::IsNullOrWhiteSpace($ApiUser)) {
        $securePassword = ConvertTo-SecureString $ApiPassword -AsPlainText -Force
        $credential = [pscredential]::new($ApiUser, $securePassword)
        $requestParams['Credential'] = $credential
    }

    if ($headers.Count -gt 0) {
        $requestParams['Headers'] = $headers
    }

    try {
        $response = Invoke-RestMethod @requestParams -UseBasicParsing
    }
    catch {
        throw "Unable to query Nagios API: $($_.Exception.Message)"
    }

    $container = $response
    if ($null -ne $response) {
        foreach ($propertyName in @('data', 'result', 'objects', 'hosts', 'hostlist')) {
            if ($response.PSObject.Properties.Name -contains $propertyName) {
                $container = $response.$propertyName
                break
            }
        }
    }

    if ($container -and $container.PSObject.Properties.Name -contains 'hosts') {
        $container = $container.hosts
    }
    elseif ($container -and $container.PSObject.Properties.Name -contains 'host') {
        $container = $container.host
    }

    $hostRecords = @()
    if ($container -is [System.Collections.IEnumerable] -and -not ($container -is [string])) {
        $hostRecords = @($container)
    }
    else {
        $hostRecords = @($container)
    }

    $filteredHosts = foreach ($entry in $hostRecords) {
        if ($null -eq $entry) { continue }

        $hostName = $null
        foreach ($propName in @('name', 'host_name', 'hostName', 'display_name')) {
            if ($entry.PSObject.Properties.Name -contains $propName) {
                $hostName = [string]$entry.$propName
                break
            }
        }

        if ([string]::IsNullOrWhiteSpace($hostName)) { continue }

        $hostGroups = @()
        foreach ($propName in @('hostgroups', 'hostgroup', 'groups', 'host_group')) {
            if ($entry.PSObject.Properties.Name -contains $propName) {
                $rawValue = $entry.$propName
                if ($rawValue -is [string]) {
                    $hostGroups = @($rawValue -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                }
                elseif ($rawValue -is [System.Collections.IEnumerable] -and -not ($rawValue -is [string])) {
                    $hostGroups = @($rawValue | ForEach-Object {
                        if ($_ -is [string]) { $_ } elseif ($_.PSObject.Properties.Name -contains 'name') { $_.name } else { [string]$_ }
                    })
                }
                break
            }
        }

        if ($HostGroups.Count -gt 0) {
            $matchesHostGroup = $false
            foreach ($groupName in $HostGroups) {
                if ($hostGroups -contains $groupName) {
                    $matchesHostGroup = $true
                    break
                }
            }
            if (-not $matchesHostGroup) { continue }
        }

        $shouldFilter = $false
        foreach ($excludePattern in $ExcludePatterns) {
            if ([string]::IsNullOrWhiteSpace($excludePattern)) { continue }

            try {
                if ($hostName -match $excludePattern) {
                    $shouldFilter = $true
                    break
                }
            }
            catch {
                Write-Warning "Invalid exclusion regex '$excludePattern': $($_.Exception.Message)"
            }
        }
        if ($shouldFilter) { continue }

        [pscustomobject]@{
            Name = $hostName
            HostGroups = ($hostGroups -join ',')
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($OutputFile)) {
        if (-not ([System.IO.Path]::IsPathRooted($OutputFile))) {
            $OutputFile = Join-Path (Get-Location) $OutputFile
        }

        $filteredHosts | Select-Object -ExpandProperty Name | Set-Content -Path $OutputFile -Encoding UTF8
    }

    return @($filteredHosts)
}

function Print-Menu {
    Clear

    $groupNames = @($devices | ForEach-Object { $_.Group } | Where-Object { $_ -and $_.Trim() } | Select-Object -Unique)
    if ($groupNames.Count -eq 0) {
        $groupNames = @("Default")
    }

    $groupColumns = foreach ($groupName in $groupNames) {
        $items = @(
            $devices |
            Where-Object { $_.Group -eq $groupName } |
            Sort-Object No |
            ForEach-Object { "{0}. {1}" -f $_.No, $_.Name }
        )

        $maxTextLength = if ($items.Count -gt 0) {
            ($items | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
        }
        else {
            0
        }

        [pscustomobject]@{
            Name = $groupName
            Width = [Math]::Max($groupName.Length, $maxTextLength) + 2
            Items = $items
        }
    }

    $maxRows = if ($groupColumns.Count -gt 0) {
        ($groupColumns | ForEach-Object { $_.Items.Count } | Measure-Object -Maximum).Maximum
    }
    else {
        0
    }

    $menuWidth = [Math]::Max(80, (($groupColumns | ForEach-Object { $_.Width + 2 } | Measure-Object -Sum).Sum + $groupColumns.Count + 1))
    $border = "+" + (($groupColumns | ForEach-Object { "-" * ($_.Width + 2) }) -join "+") + "+"
    $header = (($groupColumns | ForEach-Object { " " + (Format-MenuCell -Text $_.Name -Width $_.Width) + " " }) -join "|")

    Write-Host ""
    Write-Host "==================== DEVICE MANAGEMENT ===================="
    Write-Host ""
    Write-Host $border
    Write-Host $header
    Write-Host $border

    for ($i = 0; $i -lt $maxRows; $i++) {
        $cells = foreach ($column in $groupColumns) {
            $item = if ($i -lt $column.Items.Count) { $column.Items[$i] } else { "" }
            " " + (Format-MenuCell -Text $item -Width $column.Width) + " "
        }

        Write-Host (($cells -join "|") )
    }

    Write-Host $border
    Write-Host ""
    Write-Host ("[A] Add Credential")
    Write-Host ("[V] View Credential")
    Write-Host ("[R] Remove Credential")
    Write-Host ("[Q] Quit")
    Write-Host ""
    $r=Read-Host "Select an option"
    return $r
}

function Show-CredentialDialog {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$Title = "Credential"
    )

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop

    $form = [System.Windows.Forms.Form]::new()
    $form.Text = $Title
    $form.Width = 420
    $form.Height = 280
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen

    $y = 20
    $labels = @(
        @{ Name = "Name"; Y = $y },
        @{ Name = "Description"; Y = $y + 50 },
        @{ Name = "Username"; Y = $y + 100 },
        @{ Name = "Password"; Y = $y + 150 }
    )

    foreach ($label in $labels) {
        $ctrl = [System.Windows.Forms.Label]::new()
        $ctrl.Text = $label.Name
        $ctrl.Location = [System.Drawing.Point]::new(20, $label.Y)
        $ctrl.AutoSize = $true
        $form.Controls.Add($ctrl)
    }

    $nameBox = [System.Windows.Forms.TextBox]::new()
    $nameBox.Location = [System.Drawing.Point]::new(120, 20)
    $nameBox.Width = 260
    $form.Controls.Add($nameBox)

    $descriptionBox = [System.Windows.Forms.TextBox]::new()
    $descriptionBox.Location = [System.Drawing.Point]::new(120, 70)
    $descriptionBox.Width = 260
    $form.Controls.Add($descriptionBox)

    $usernameBox = [System.Windows.Forms.TextBox]::new()
    $usernameBox.Location = [System.Drawing.Point]::new(120, 120)
    $usernameBox.Width = 260
    $form.Controls.Add($usernameBox)

    $passwordBox = [System.Windows.Forms.TextBox]::new()
    $passwordBox.Location = [System.Drawing.Point]::new(120, 170)
    $passwordBox.Width = 260
    $passwordBox.UseSystemPasswordChar = $true
    $form.Controls.Add($passwordBox)

    $okButton = [System.Windows.Forms.Button]::new()
    $okButton.Text = "Save"
    $okButton.Location = [System.Drawing.Point]::new(140, 210)
    $okButton.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($okButton)

    $cancelButton = [System.Windows.Forms.Button]::new()
    $cancelButton.Text = "Cancel"
    $cancelButton.Location = [System.Drawing.Point]::new(230, 210)
    $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($cancelButton)

    $form.AcceptButton = $okButton
    $form.CancelButton = $cancelButton

    $result = $form.ShowDialog()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        return [pscustomobject]@{
            Name = $nameBox.Text
            Description = $descriptionBox.Text
            Username = $usernameBox.Text
            Password = $passwordBox.Text
        }
    }

    return $null
}

function Show-CachedCredentialDialog {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$Mode = "View"
    )

    if ($null -eq $script:CredentialCache -or $script:CredentialCache.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("No cached credentials found.", "Device Management") | Out-Null
        return
    }

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop

    $form = [System.Windows.Forms.Form]::new()
    $form.Text = if ($Mode -eq "Remove") { "Remove Credential" } else { "View Credential" }
    $form.Width = 360
    $form.Height = 260
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen

    $label = [System.Windows.Forms.Label]::new()
    $label.Text = "Select a cached credential"
    $label.Location = [System.Drawing.Point]::new(20, 20)
    $label.AutoSize = $true
    $form.Controls.Add($label)

    $listBox = [System.Windows.Forms.ListBox]::new()
    $listBox.Location = [System.Drawing.Point]::new(20, 50)
    $listBox.Width = 300
    $listBox.Height = 120
    foreach ($name in @($script:CredentialCache.Keys | Sort-Object)) {
        $listBox.Items.Add($name) | Out-Null
    }
    $form.Controls.Add($listBox)

    $actionButton = [System.Windows.Forms.Button]::new()
    $actionButton.Text = if ($Mode -eq "Remove") { "Remove" } else { "Show" }
    $actionButton.Location = [System.Drawing.Point]::new(20, 190)
    $form.Controls.Add($actionButton)

    $cancelButton = [System.Windows.Forms.Button]::new()
    $cancelButton.Text = "Cancel"
    $cancelButton.Location = [System.Drawing.Point]::new(120, 190)
    $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($cancelButton)

    $actionButton.Add_Click({
        if ($listBox.SelectedItem) {
            $selectedName = [string]$listBox.SelectedItem
            if ($Mode -eq "Remove") {
                $script:CredentialCache.Remove($selectedName)
                [System.Windows.Forms.MessageBox]::Show("Removed '$selectedName' from cache.", "Device Management") | Out-Null
                $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $form.Close()
            }
            else {
                $cred = $script:CredentialCache[$selectedName]
                [System.Windows.Forms.MessageBox]::Show(("Name: {0}`nUsername: {1}`nDescription: {2}" -f $cred.Name, $cred.Username, $cred.Description), "Credential Details") | Out-Null
            }
        }
        else {
            [System.Windows.Forms.MessageBox]::Show("Please select a credential first.", "Device Management") | Out-Null
        }
    })

    $form.ShowDialog() | Out-Null
}

function Show-DeviceManagementGui {
    [CmdletBinding()]
    param()

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop

    $form = [System.Windows.Forms.Form]::new()
    $form.Text = "Device Management"
    $form.Width = 900
    $form.Height = 620
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen

    $label = [System.Windows.Forms.Label]::new()
    $label.Text = "Group"
    $label.Location = [System.Drawing.Point]::new(20, 20)
    $label.AutoSize = $true
    $form.Controls.Add($label)

    $groupCombo = [System.Windows.Forms.ComboBox]::new()
    $groupCombo.Location = [System.Drawing.Point]::new(70, 20)
    $groupCombo.Width = 180
    $groupCombo.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $groupCombo.Items.Add("All") | Out-Null
    foreach ($name in @($devices | ForEach-Object { $_.Group } | Where-Object { $_ -and $_.Trim() } | Select-Object -Unique | Sort-Object)) {
        $groupCombo.Items.Add($name) | Out-Null
    }
    $groupCombo.SelectedIndex = 0
    $form.Controls.Add($groupCombo)

    $deviceList = [System.Windows.Forms.ListBox]::new()
    $deviceList.Location = [System.Drawing.Point]::new(20, 60)
    $deviceList.Width = 840
    $deviceList.Height = 430
    $deviceList.Font = [System.Drawing.Font]::new("Consolas", 10)
    $form.Controls.Add($deviceList)

    $refreshDeviceList = {
        $deviceList.Items.Clear()
        $selectedGroup = [string]$groupCombo.SelectedItem
        $filteredDevices = if ($selectedGroup -eq "All") { $devices } else { @($devices | Where-Object { $_.Group -eq $selectedGroup }) }
        foreach ($device in @($filteredDevices | Sort-Object No)) {
            $displayText = "{0}. {1} [{2}]" -f $device.No, $device.Name, $device.Description
            $deviceList.Items.Add($displayText) | Out-Null
        }
    }

    $groupCombo.Add_SelectedIndexChanged($refreshDeviceList)
    $refreshDeviceList.Invoke()

    $connectButton = [System.Windows.Forms.Button]::new()
    $connectButton.Text = "Connect"
    $connectButton.Location = [System.Drawing.Point]::new(20, 510)
    $connectButton.Add_Click({
        if ($deviceList.SelectedIndex -ge 0) {
            $selectedText = [string]$deviceList.SelectedItem
            $selectedNo = ($selectedText -split '\.')[0]
            $selectedDevice = @($devices | Where-Object { [string]$_.No -eq $selectedNo })[0]
            if ($selectedDevice) {
                Connect-Device -Device $selectedDevice
            }
        }
        else {
            [System.Windows.Forms.MessageBox]::Show("Please select a device first.", "Device Management") | Out-Null
        }
    })
    $form.Controls.Add($connectButton)

    $addButton = [System.Windows.Forms.Button]::new()
    $addButton.Text = "Add Credential"
    $addButton.Location = [System.Drawing.Point]::new(140, 510)
    $addButton.Add_Click({
        $credentialData = Show-CredentialDialog -Title "Add Credential"
        if ($null -ne $credentialData -and -not [string]::IsNullOrWhiteSpace($credentialData.Name)) {
            if ($script:CredentialCache.ContainsKey($credentialData.Name)) {
                [System.Windows.Forms.MessageBox]::Show("Credential already exists in cache.", "Device Management") | Out-Null
                return
            }

            $script:CredentialCache[$credentialData.Name] = [pscustomobject]@{
                Name = $credentialData.Name
                Description = $credentialData.Description
                Username = $credentialData.Username
                Password = $credentialData.Password
            }
            [System.Windows.Forms.MessageBox]::Show("Credential saved to session cache.", "Device Management") | Out-Null
        }
    })
    $form.Controls.Add($addButton)

    $viewButton = [System.Windows.Forms.Button]::new()
    $viewButton.Text = "View Credential"
    $viewButton.Location = [System.Drawing.Point]::new(280, 510)
    $viewButton.Add_Click({
        Show-CachedCredentialDialog -Mode "View"
    })
    $form.Controls.Add($viewButton)

    $removeButton = [System.Windows.Forms.Button]::new()
    $removeButton.Text = "Remove Credential"
    $removeButton.Location = [System.Drawing.Point]::new(420, 510)
    $removeButton.Add_Click({
        Show-CachedCredentialDialog -Mode "Remove"
    })
    $form.Controls.Add($removeButton)

    $exitButton = [System.Windows.Forms.Button]::new()
    $exitButton.Text = "Exit"
    $exitButton.Location = [System.Drawing.Point]::new(580, 510)
    $exitButton.Add_Click({
        $form.Close()
    })
    $form.Controls.Add($exitButton)

    $form.Add_FormClosing({
        $script:CredentialCache = @{}
    })

    [System.Windows.Forms.Application]::Run($form)
}

############ Connection #####################
function Connect-Device {
    [CmdletBinding()]
    param(
        [Parameter()]
        $Device
    )
    $sessionCredential = Get-SessionCredential -CredentialName $Device.Cred
    $username = $sessionCredential.Username
    $password = $sessionCredential.Password
    Write-Host "Connecting to" $Device.Description "-" $Device.Name "-" $Device.IP
    $add=$Device.IP

    start-process $sshcmd -ArgumentList "$username@$add -pw $password"
}

################ EXIT ##############
function Exit-Program {
    Write-Host "Session credentials cleared."
    timeout /t 3
    Exit
}

################# ADD Credential ################
function Add-Credential {
    Write-Host "Credential to add to session cache?"
    $n = Read-Host "Name"
    $d = Read-Host "Description"
    $u = Read-Host "Username"
    $securePassword = Read-Host "Password" -AsSecureString
    $p = [System.Net.NetworkCredential]::new([string]::Empty, $securePassword).Password

    if ($script:CredentialCache.ContainsKey($n)) {
        Write-Host "Credential Name Exists in cache"
        return
    }

    $script:CredentialCache[$n] = [pscustomobject]@{
        Name = $n
        Description = $d
        Username = $u
        Password = $p
    }

    Write-Host "Credential saved to session cache!"
}

###################### View Credential ###########
function View-Credential {
    if ($null -eq $script:CredentialCache -or $script:CredentialCache.Count -eq 0) {
        Write-Host "No cached credentials found"
        return
    }

    Write-Host "These are cached credentials:"
    $cachedNames = @($script:CredentialCache.Keys | Sort-Object)
    foreach ($name in $cachedNames) {
        Write-Host $name
    }

    $a = Read-Host "Credential to view"
    $cred = $script:CredentialCache[$a]
    if ($null -eq $cred) {
        Write-Host "Credential not found in cache"
        return
    }

    Write-Host ("Username: {0}" -f $cred.Username)
    if ($cred.Description) {
        Write-Host ("Description: {0}" -f $cred.Description)
    }

    $choice = Read-Host "Enter V to view password or C to copy password"
    if ($choice -eq "V" -or $choice -eq "v") {
        Write-Host $cred.Password
        timeout /t 10
    }
    elseif ($choice -eq "C" -or $choice -eq "c") {
        Set-Clipboard $cred.Password
        Write-Host "Password copied to clipboard!"
        timeout /t 3
    }
    else {
        Write-Host "Wrong choice!"
    }
}

###################### Remove Credential ###########
function Remove-Credential {
    if ($null -eq $script:CredentialCache -or $script:CredentialCache.Count -eq 0) {
        Write-Host "No cached credentials found"
        return
    }

    Write-Host "These are cached credentials:"
    $cachedNames = @($script:CredentialCache.Keys | Sort-Object)
    foreach ($name in $cachedNames) {
        Write-Host $name
    }

    $n = Read-Host "Credential to remove"
    $a = Read-Host "Are you sure? [Y/N]"

    if ($a -eq "Y" -or $a -eq "y") {
        if ($script:CredentialCache.ContainsKey($n)) {
            $script:CredentialCache.Remove($n)
            Write-Host "Credential removed from cache!"
        }
        else {
            Write-Host "Credential not found in cache"
        }
    }
}


################ MAIN ############

############# Variable ##############
$config = Parse-IniFile("devmgmt.ini")
$folder = $config["CONFIG"]["folder"]
$sshcmd = $config["CONFIG"]["sshcmd"]
$pfxfile = $folder + "\" + $config["CONFIG"]["pfxfile"]
$certname = $config["CONFIG"]["certname"]
$devicefile = $folder + "\" + $config["CONFIG"]["devicefile"]
$nagiosApiUrl = $config["CONFIG"]["nagios_api_url"]
$nagiosApiUser = $config["CONFIG"]["nagios_api_user"]
$nagiosApiPassword = $config["CONFIG"]["nagios_api_password"]
$nagiosApiToken = $config["CONFIG"]["nagios_api_token"]
$nagiosApiAuthType = if ($config["CONFIG"]["nagios_api_auth_type"]) { $config["CONFIG"]["nagios_api_auth_type"] } else { "basic" }
$nagiosApiTimeout = if ($config["CONFIG"]["nagios_api_timeout"]) { [int]$config["CONFIG"]["nagios_api_timeout"] } else { 30 }
$nagiosExcludePatterns = @()
if ($config["CONFIG"]["nagios_exclude_chars"]) {
    $nagiosExcludePatterns = @($config["CONFIG"]["nagios_exclude_chars"] -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
}
$nagiosHostGroups = @()
if ($config["CONFIG"]["nagios_hostgroups"]) {
    $nagiosHostGroups = @($config["CONFIG"]["nagios_hostgroups"] -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
}
$nagiosOutputFile = $config["CONFIG"]["nagios_output_file"]

$script:CredentialCache = @{}

$devices = Import-Csv $devicefile

if (-not $env:OS -or $env:OS -notmatch 'Windows') {
    Write-Host "This GUI version requires Windows PowerShell or PowerShell 7 on Windows."
    exit 1
}

Show-DeviceManagementGui