param(
    [string]$ConfigFile = "devmgmt.ini",
    [string]$ApiUrl,
    [string]$ApiUser,
    [string]$ApiPassword,
    [string]$ApiToken,
    [string]$ApiAuthType,
    [int]$TimeoutSeconds = 30,
    [string[]]$ExcludePatterns,
    [string[]]$HostGroups,
    [string]$OutputFile,
    [string]$NagiosHost
)

function Parse-IniFile ($file) {
    $ini = @{}
    $section = "NO_SECTION"
    $ini[$section] = @{}

    if (-not (Test-Path $file)) {
        throw "Configuration file '$file' does not exist"
    }

    switch -regex -file $file {
        '^\[(.+)\]$' {
            $section = $matches[1].Trim()
            $ini[$section] = @{}
        }
        '^\s*([^#].+?)\s*=\s*(.*)' {
            $name, $value = $matches[1..2]
            if (!($name.StartsWith(";"))) {
                $ini[$section][$name] = $value.Trim()
            }
        }
    }

    return $ini
}

function Get-EffectiveNagiosApiToken {
    param(
        [string]$ConfiguredToken,
        [string]$ConfiguredAuthType,
        [string]$ConfiguredUser,
        [string]$ConfiguredPassword
    )

    if (-not [string]::IsNullOrWhiteSpace($ConfiguredToken)) {
        return $ConfiguredToken
    }

    $envVarName = 'NAGIOS_API_KEY'
    $envValue = [Environment]::GetEnvironmentVariable($envVarName)
    if (-not [string]::IsNullOrWhiteSpace($envValue)) {
        return $envValue
    }

    if ($ConfiguredAuthType -eq 'apikey' -or $ConfiguredAuthType -eq 'token') {
        $promptText = if ($ConfiguredAuthType -eq 'apikey') { 'Nagios API key' } else { 'Nagios API token' }
        Write-Host "Enter $promptText" -ForegroundColor Yellow
        $enteredValue = Read-Host "$promptText"
        if (-not [string]::IsNullOrWhiteSpace($enteredValue)) {
            return $enteredValue
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ConfiguredUser) -and -not [string]::IsNullOrWhiteSpace($ConfiguredPassword)) {
        return [pscustomobject]@{
            Username = $ConfiguredUser
            Password = $ConfiguredPassword
        }
    }

    return $null
}

function Get-NagiosHostDetails {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$NagiosHost,

        [Parameter()]
        [string]$ApiUser,

        [Parameter()]
        [string]$ApiPassword,

        [Parameter()]
        [string]$ApiToken,

        [Parameter()]
        [string]$ApiAuthType,

        [Parameter()]
        [int]$TimeoutSeconds = 30
    )

    if ([string]::IsNullOrWhiteSpace($NagiosHost)) {
        return @{}
    }

    $resolvedToken = Get-EffectiveNagiosApiToken -ConfiguredToken $ApiToken -ConfiguredAuthType $ApiAuthType -ConfiguredUser $ApiUser -ConfiguredPassword $ApiPassword
    $apiUrl = "https://$NagiosHost/nagiosxi/api/v1/objects/host"

    $queryParams = @{
        pretty = '1'
        orderby = 'host_name:a'
    }

    if ($ApiAuthType -eq 'apikey' -or $ApiAuthType -eq 'token') {
        $queryParams['apikey'] = $resolvedToken
    }

    $requestUri = [System.UriBuilder]::new($apiUrl)
    $requestUri.Query = [System.Web.HttpUtility]::ParseQueryString($requestUri.Query).ToString()
    if ($requestUri.Query) {
        $requestUri.Query = $requestUri.Query.TrimStart('?')
    }

    $queryString = [System.Web.HttpUtility]::ParseQueryString([string]::Empty)
    foreach ($key in $queryParams.Keys) {
        if ($null -ne $queryParams[$key]) {
            $queryString[$key] = [string]$queryParams[$key]
        }
    }

    if ($requestUri.Query) {
        $requestUri.Query = "$($requestUri.Query)&$($queryString.ToString())"
    }
    else {
        $requestUri.Query = $queryString.ToString()
    }

    $requestParams = @{
        Uri = $requestUri.Uri.AbsoluteUri
        Method = 'Get'
        TimeoutSec = $TimeoutSeconds
    }

    $headers = @{}
    if ($ApiAuthType -eq 'token' -and -not [string]::IsNullOrWhiteSpace($resolvedToken)) {
        $headers['Authorization'] = "Bearer $resolvedToken"
    }
    elseif ($ApiAuthType -eq 'apikey' -and -not [string]::IsNullOrWhiteSpace($resolvedToken)) {
        $headers['X-Api-Key'] = $resolvedToken
    }
    elseif ($resolvedToken -and $resolvedToken.PSObject.Properties.Name -contains 'Username') {
        $requestParams['Credential'] = [pscredential]::new($resolvedToken.Username, (ConvertTo-SecureString $resolvedToken.Password -AsPlainText -Force))
    }

    if ($headers.Count -gt 0) {
        $requestParams['Headers'] = $headers
    }

    try {
        $response = Invoke-RestMethod @requestParams -UseBasicParsing
    }
    catch {
        return @{}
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

    $detailsByName = @{}
    foreach ($entry in $hostRecords) {
        if ($null -eq $entry) { continue }

        $detailName = $null
        foreach ($propName in @('name', 'host_name', 'hostName', 'display_name')) {
            if ($entry.PSObject.Properties.Name -contains $propName) {
                $detailName = [string]$entry.$propName
                break
            }
        }

        if ([string]::IsNullOrWhiteSpace($detailName)) { continue }

        $alias = $null
        foreach ($propName in @('alias', 'display_name', 'host_alias')) {
            if ($entry.PSObject.Properties.Name -contains $propName) {
                $alias = [string]$entry.$propName
                break
            }
        }

        $address = $null
        foreach ($propName in @('address', 'host_address', 'hostAddress', 'ip_address', 'ip')) {
            if ($entry.PSObject.Properties.Name -contains $propName) {
                $address = [string]$entry.$propName
                break
            }
        }

        $detailsByName[$detailName] = [pscustomobject]@{
            Name = $detailName
            Alias = $alias
            Address = $address
        }
    }

    return $detailsByName
}

function Get-NagiosHostGroup {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$ApiUrl,

        [Parameter()]
        [string]$ApiUser,

        [Parameter()]
        [string]$ApiPassword,

        [Parameter()]
        [string]$ApiToken,

        [Parameter()]
        [string]$ApiAuthType,

        [Parameter()]
        [int]$TimeoutSeconds = 30,

        [Parameter()]
        [string[]]$ExcludePatterns,

        [Parameter()]
        [string[]]$HostGroups,

        [Parameter()]
        [string]$OutputFile,

        [Parameter()]
        [string]$NagiosHost
    )

    if ([string]::IsNullOrWhiteSpace($NagiosHost)) {
        throw 'nagios_host is not configured'
    }

    if ([string]::IsNullOrWhiteSpace($ApiUrl)) {
        $ApiUrl = "https://$NagiosHost/nagiosxi/api/v1/config/hostgroup"
    }

    $resolvedToken = Get-EffectiveNagiosApiToken -ConfiguredToken $ApiToken -ConfiguredAuthType $ApiAuthType -ConfiguredUser $ApiUser -ConfiguredPassword $ApiPassword

    $targetGroupNames = @($HostGroups | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($targetGroupNames.Count -eq 0) {
        $targetGroupNames = @('')
    }

    $allResults = @()
    $hostDetails = Get-NagiosHostDetails -NagiosHost $NagiosHost -ApiUser $ApiUser -ApiPassword $ApiPassword -ApiToken $ApiToken -ApiAuthType $ApiAuthType -TimeoutSeconds $TimeoutSeconds

    foreach ($group in $targetGroupNames) {
        Write-Host "Querying Nagios hostgroup: $group" -ForegroundColor Cyan

        $queryParams = @{ pretty = '1' }
        if ($ApiAuthType -eq 'apikey' -or $ApiAuthType -eq 'token') {
            $queryParams['apikey'] = $resolvedToken
        }
        if (-not [string]::IsNullOrWhiteSpace($group)) {
            $queryParams['hostgroup_name'] = $group
        }

        $requestUri = [System.UriBuilder]::new($ApiUrl)
        $requestUri.Query = [System.Web.HttpUtility]::ParseQueryString($requestUri.Query).ToString()
        if ($requestUri.Query) {
            $requestUri.Query = $requestUri.Query.TrimStart('?')
        }

        $queryString = [System.Web.HttpUtility]::ParseQueryString([string]::Empty)
        foreach ($key in $queryParams.Keys) {
            if ($null -ne $queryParams[$key]) {
                $queryString[$key] = [string]$queryParams[$key]
            }
        }

        if ($requestUri.Query) {
            $requestUri.Query = "$($requestUri.Query)&$($queryString.ToString())"
        }
        else {
            $requestUri.Query = $queryString.ToString()
        }

        $requestParams = @{
            Uri = $requestUri.Uri.AbsoluteUri
            Method = 'Get'
            TimeoutSec = $TimeoutSeconds
        }

        $headers = @{}
        if ($ApiAuthType -eq 'token' -and -not [string]::IsNullOrWhiteSpace($resolvedToken)) {
            $headers['Authorization'] = "Bearer $resolvedToken"
        }
        elseif ($ApiAuthType -eq 'apikey' -and -not [string]::IsNullOrWhiteSpace($resolvedToken)) {
            $headers['X-Api-Key'] = $resolvedToken
        }
        elseif ($resolvedToken -and $resolvedToken.PSObject.Properties.Name -contains 'Username') {
            $requestParams['Credential'] = [pscredential]::new($resolvedToken.Username, (ConvertTo-SecureString $resolvedToken.Password -AsPlainText -Force))
        }

        if ($headers.Count -gt 0) {
            $requestParams['Headers'] = $headers
        }

        try {
            $response = Invoke-RestMethod @requestParams -UseBasicParsing
        }
        catch {
            throw "Unable to query Nagios API for host group '$group': $($_.Exception.Message)"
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

        foreach ($entry in $hostRecords) {
            if ($null -eq $entry) { continue }

            $entryGroupName = $null
            foreach ($propName in @('hostgroup_name', 'hostgroupName', 'name')) {
                if ($entry.PSObject.Properties.Name -contains $propName) {
                    $entryGroupName = [string]$entry.$propName
                    break
                }
            }
            if ([string]::IsNullOrWhiteSpace($entryGroupName) -and -not [string]::IsNullOrWhiteSpace($group)) {
                $entryGroupName = $group
            }

            $hostName = $null
            foreach ($propName in @('name', 'host_name', 'hostName', 'display_name', 'hostgroup_name', 'hostgroupName')) {
                if ($entry.PSObject.Properties.Name -contains $propName) {
                    $hostName = [string]$entry.$propName
                    break
                }
            }

            $alias = $null
            foreach ($propName in @('alias', 'display_name', 'host_alias')) {
                if ($entry.PSObject.Properties.Name -contains $propName) {
                    $alias = [string]$entry.$propName
                    break
                }
            }

            $address = $null
            foreach ($propName in @('address', 'host_address', 'hostAddress', 'ip_address', 'ip')) {
                if ($entry.PSObject.Properties.Name -contains $propName) {
                    $address = [string]$entry.$propName
                    break
                }
            }

            $memberHosts = @()
            foreach ($propName in @('members', 'hosts')) {
                if ($entry.PSObject.Properties.Name -contains $propName) {
                    $rawValue = $entry.$propName
                    if ($rawValue -is [string]) {
                        $memberHosts = @($rawValue -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                    }
                    elseif ($rawValue -is [System.Collections.IEnumerable] -and -not ($rawValue -is [string])) {
                        $memberHosts = @($rawValue | ForEach-Object {
                            if ($_ -is [string]) { $_ } elseif ($_.PSObject.Properties.Name -contains 'name') { $_.name } elseif ($_.PSObject.Properties.Name -contains 'host_name') { $_.host_name } elseif ($_.PSObject.Properties.Name -contains 'hostName') { $_.hostName } elseif ($_.PSObject.Properties.Name -contains 'display_name') { $_.display_name } else { [string]$_ }
                        })
                    }
                    break
                }
            }

            if ($memberHosts.Count -gt 0) {
                foreach ($memberHost in $memberHosts) {
                    if ([string]::IsNullOrWhiteSpace($memberHost)) { continue }

                    $shouldFilter = $false
                    foreach ($excludePattern in $ExcludePatterns) {
                        if ([string]::IsNullOrWhiteSpace($excludePattern)) { continue }

                        try {
                            if ($memberHost -match $excludePattern) {
                                $shouldFilter = $true
                                break
                            }
                        }
                        catch {
                            Write-Warning "Invalid exclusion regex '$excludePattern': $($_.Exception.Message)"
                        }
                    }
                    if ($shouldFilter) { continue }

                    $detailInfo = $null
                    if ($hostDetails -and $hostDetails.ContainsKey([string]$memberHost)) {
                        $detailInfo = $hostDetails[[string]$memberHost]
                    }

                    $detailAlias = $alias
                    $detailAddress = $address
                    if ($detailInfo) {
                        if ([string]::IsNullOrWhiteSpace($detailAlias) -and $detailInfo.PSObject.Properties.Name -contains 'Alias') {
                            $detailAlias = $detailInfo.Alias
                        }
                        if ([string]::IsNullOrWhiteSpace($detailAddress) -and $detailInfo.PSObject.Properties.Name -contains 'Address') {
                            $detailAddress = $detailInfo.Address
                        }
                    }

                    $allResults += [pscustomobject]@{
                        Name = [string]$memberHost
                        HostGroups = if ($entryGroupName) { $entryGroupName } else { $hostName }
                        Alias = $detailAlias
                        Address = $detailAddress
                    }
                }
                continue
            }

            if ([string]::IsNullOrWhiteSpace($hostName)) { continue }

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

            $detailInfo = $null
            if ($hostDetails -and $hostDetails.ContainsKey([string]$hostName)) {
                $detailInfo = $hostDetails[[string]$hostName]
            }

            $detailAlias = $alias
            $detailAddress = $address
            if ($detailInfo) {
                if ([string]::IsNullOrWhiteSpace($detailAlias) -and $detailInfo.PSObject.Properties.Name -contains 'Alias') {
                    $detailAlias = $detailInfo.Alias
                }
                if ([string]::IsNullOrWhiteSpace($detailAddress) -and $detailInfo.PSObject.Properties.Name -contains 'Address') {
                    $detailAddress = $detailInfo.Address
                }
            }

            $allResults += [pscustomobject]@{
                Name = $hostName
                HostGroups = if ($entryGroupName) { $entryGroupName } else { ($HostGroups -join ',') }
                Alias = $detailAlias
                Address = $detailAddress
            }
        }
    }

    return @($allResults)
}

function Get-DeviceList {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$ApiUrl,

        [Parameter()]
        [string]$ApiUser,

        [Parameter()]
        [string]$ApiPassword,

        [Parameter()]
        [string]$ApiToken,

        [Parameter()]
        [string]$ApiAuthType,

        [Parameter()]
        [int]$TimeoutSeconds = 30,

        [Parameter()]
        [string[]]$ExcludePatterns,

        [Parameter()]
        [string[]]$HostGroups,

        [Parameter()]
        [string]$OutputFile,

        [Parameter()]
        [string]$NagiosHost

    )

    $nagiosHosts = Get-NagiosHostGroup -ApiUrl $ApiUrl -ApiUser $ApiUser -ApiPassword $ApiPassword -ApiToken $ApiToken -ApiAuthType $ApiAuthType -TimeoutSeconds $TimeoutSeconds -ExcludePatterns $ExcludePatterns -HostGroups $HostGroups -OutputFile $OutputFile -NagiosHost $NagiosHost

    $deviceList = @()
    $index = 1
    foreach ($device in $nagiosHosts) {
        if ($null -eq $device) { continue }

        $deviceList += [pscustomobject]@{
            No = $index
            Name = $device.Name
            Description = if ($device.PSObject.Properties.Name -contains 'Alias' -and -not [string]::IsNullOrWhiteSpace($device.Alias)) { $device.Alias } else { '' }
            IP = if ($device.PSObject.Properties.Name -contains 'Address' -and -not [string]::IsNullOrWhiteSpace($device.Address)) { $device.Address } else { '' }
            Cred = 'c1'
            Group = if ($device.PSObject.Properties.Name -contains 'HostGroups' -and -not [string]::IsNullOrWhiteSpace($device.HostGroups)) { $device.HostGroups } else { ($HostGroups -join ',') }
        }
        $index++
    }

    if (-not [string]::IsNullOrWhiteSpace($OutputFile)) {
        if (-not ([System.IO.Path]::IsPathRooted($OutputFile))) {
            $OutputFile = Join-Path (Get-Location) $OutputFile
        }

        $deviceList | Export-Csv -Path $OutputFile -NoTypeInformation -Encoding UTF8
    }

    return @($deviceList)
}

$config = Parse-IniFile $ConfigFile
$cfg = $config['CONFIG']

$resolvedNagiosHost = if ($NagiosHost) { $NagiosHost } else { $cfg['nagios_host'] }
$resolvedApiUrl = if ($ApiUrl) { $ApiUrl } else { $cfg['nagios_api_url'] }
$resolvedApiUser = if ($ApiUser) { $ApiUser } else { $cfg['nagios_api_user'] }
$resolvedApiPassword = if ($ApiPassword) { $ApiPassword } else { $cfg['nagios_api_password'] }
$resolvedApiToken = if ($ApiToken) { $ApiToken } else { $cfg['nagios_api_token'] }
$resolvedApiAuthType = if ($ApiAuthType) { $ApiAuthType } else { if ($cfg['nagios_api_auth_type']) { $cfg['nagios_api_auth_type'] } else { 'basic' } }
$resolvedTimeoutSeconds = if ($TimeoutSeconds -ne 30) { $TimeoutSeconds } else { if ($cfg['nagios_api_timeout']) { [int]$cfg['nagios_api_timeout'] } else { 30 } }
$resolvedExcludePatterns = if ($ExcludePatterns) { $ExcludePatterns } else {
    if ($cfg['nagios_exclude_chars']) {
        @($cfg['nagios_exclude_chars'] -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    }
    else { @() }
}
$resolvedHostGroups = if ($HostGroups) { $HostGroups } else {
    if ($cfg['nagios_hostgroups']) {
        @($cfg['nagios_hostgroups'] -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    }
    else { @() }
}
$resolvedOutputFile = if ($OutputFile) { $OutputFile } else { $cfg['nagios_output_file'] }

#$requestedHostGroup = if ($HostgroupName) { $HostgroupName } elseif ($cfg['nagios_hostgroup_name']) { $cfg['nagios_hostgroup_name'] } elseif ($cfg['nagios_hostgroups']) { @($cfg['nagios_hostgroups'] -split '[,;]') | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1 } elseif ($resolvedHostGroups -and $resolvedHostGroups.Count -gt 0) { $resolvedHostGroups[0] } else { $null }

#$results = Get-NagiosHostGroup -ApiUrl $resolvedApiUrl -ApiUser $resolvedApiUser -ApiPassword $resolvedApiPassword -ApiToken $resolvedApiToken -ApiAuthType $resolvedApiAuthType -TimeoutSeconds $resolvedTimeoutSeconds -ExcludePatterns $resolvedExcludePatterns -HostGroups $resolvedHostGroups -OutputFile $resolvedOutputFile -NagiosHost $resolvedNagiosHost

if ($null -ne $results) {
    $results | Select-Object -ExpandProperty Name
}

$deviceList = Get-DeviceList -ApiUrl $resolvedApiUrl -ApiUser $resolvedApiUser -ApiPassword $resolvedApiPassword -ApiToken $resolvedApiToken -ApiAuthType $resolvedApiAuthType -TimeoutSeconds $resolvedTimeoutSeconds -ExcludePatterns $resolvedExcludePatterns -HostGroups $resolvedHostGroups -OutputFile $resolvedOutputFile -NagiosHost $resolvedNagiosHost

if ($null -ne $deviceList) {
    $deviceList | Format-Table -AutoSize
}
