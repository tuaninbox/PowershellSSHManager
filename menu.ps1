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

    function Get-SecureCRTProcessCurrentUser {
        $procs = Get-CimInstance Win32_Process -Filter "Name='SecureCRT.exe'"

        foreach ($p in $procs) {
            $owner = $p | Invoke-CimMethod -MethodName GetOwner
            if ($owner.User -eq $env:USERNAME) {
                return $true
            }
        }

        return $false
    }
  
    $secureCRTReady = Get-SecureCRTProcessCurrentUser
  
    Start-Sleep -Seconds 3
    if ($secureCRTReady) {
        # SecureCRT already running long enough → safe to open new tab
        Write-Host "SecureCRT is ready → opening new tab"
        & $sshcmd /T /TITLE $Device.Name /SSH2 /L $username /PASSWORD $password $($Device.IP)
    }
    else {
        # SecureCRT not running or too new → start it first
        Write-Host "SecureCRT not ready → starting SecureCRT"
        Start-Process $sshcmd

        Start-Sleep -Seconds 3
        Write-Host "SecureCRT ready → opening new tab"
        & $sshcmd /T /TITLE $Device.Name /SSH2 /L $username /PASSWORD $password $($Device.IP)
    }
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
        timeout /t 3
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
        timeout /t 3
        return
    }

    Write-Host ("Username: {0}" -f $cred.Username)
    if ($cred.Description) {
        Write-Host ("Description: {0}" -f $cred.Description)
    }

    $choice = Read-Host "Enter V to view password or C to copy password"
    if ($choice -eq "V" -or $choice -eq "v") {
        $pwd = $cred.Password
        switch ($pwd.Length) {
            0 { Write-Host "Password is empty" }
            1 { Write-Host "*" }
            { $_ -lt 6 } { $pwd = $pwd.Substring(0, 1) + ('*' * ($pwd.Length -1)) }
            default {
                Write-Host ($pwd.Substring(0, 2) + ('*' * ($pwd.Length -4)) + $pwd.Substring($pwd.Length -2))
            }
        }
        timeout /t 5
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

function Clear-CredentialCache {
    $script:CredentialCache = @{}
    Write-Host "Credential cache cleared."
}



################ MAIN ############

############# Variable ##############
$config = Parse-IniFile("devmgmt.ini")
$folder = $config["CONFIG"]["folder"]
$sshcmd = $config["CONFIG"]["sshcmd"]
$pfxfile = $folder + "\" + $config["CONFIG"]["pfxfile"]
$certname = $config["CONFIG"]["certname"]
$devicefile = $folder + "\" + $config["CONFIG"]["devicefile"]

$script:CredentialCache = @{}

$devices = Import-Csv $devicefile

$script:CredentialCacheTimerStart = Get-Date
$CredentialCacheTimeoutMinutes = 3
$script:TimerInitialized = $false

# ---------------- TIMER CHECK FUNCTION ----------------
function Check-CredentialCacheTimer {
    $elapsed = (Get-Date) - $script:CredentialCacheTimerStart

    if ($elapsed.TotalMinutes -ge $CredentialCacheTimeoutMinutes) {
        Write-Host "`nCredential cache timer expired. Clearing credential cache."
        Clear-CredentialCache
        timeout /t 1 | Out-Null
        return $false   # expired
    }
    
    if ($script:TimerInitialized)) {
        Write-Host "Credential cache timer extended."
        timeout /t 1 | Out-Null
    }
    else {
        $script:TimerInitialized = $true
    }
    # Timer has NOT expired → extend/reset it automatically
    $script:CredentialCacheTimerStart = Get-Date
    return $true # still-valid
}

while ($true) {
    # Check timer BEFORE showing menu
    if (-not (Check-CredentialCacheTimer)) { return }

    # Display the menu and get user choice
    $choice = Print-Menu

    # Check timer AGAIN after user makes a selection
    if (-not (Check-CredentialCacheTimer)) { return }
    
    switch ($choice.ToUpperInvariant()) {
        "A" { Add-Credential }
        "V" { View-Credential }
        "R" { Remove-Credential }
        "Q" { return }

        default {
            # Check if user typed a number
            if ($choice -match '^\d+$') {
                $index = [int]$choice - 1

                if ($index -ge 0 -and $index -lt $devices.Count) {
                    Connect-Device -Device $devices[$index]
                }
                else {
                    Write-Host "Invalid device number"
                }
            }
            else {
                # User typed a device name → try to match
                $deviceObj = $devices | Where-Object { $_.Name.ToLower() -eq $choice.ToLower() }

                if ($deviceObj) {
                    Connect-Device -Device $deviceObj
                }
                else {
                    Write-Host "Invalid selection"
                }
            }
        }
    }
}
