<#
.SYNOPSIS
    Hardens the local WinRM (Windows Remote Management) configuration.

.DESCRIPTION
    Applies a set of WinRM service and client hardening settings, reporting
    each one as it goes. Every setting is compared with its current value
    first, so the script only changes what is actually weak and is safe to
    re-run. Supports -WhatIf, which prints the full plan and changes nothing.
    Run it elevated (as Administrator).

    By default it:
      - backs up the current config (winrm get winrm/config) next to this
        script before changing anything
      - turns off unencrypted traffic, Basic auth and CredSSP on the service
      - turns off unencrypted traffic, Basic auth, Digest auth and CredSSP
        on the client
      - clears the client TrustedHosts list
      - sets channel binding token hardening to Strict
      - lowers the service's connection and shell limits
      - reports (but does not change) who is allowed into the default
        PowerShell session configurations, and any listeners it finds

    Optional switches:
      -AllowedIP        limit the WinRM firewall rules to these addresses
      -HttpsOnly        create an HTTPS listener (self-signed cert unless
                        -CertThumbprint is given), then remove the HTTP one
      -DisableWinRM     skip all of the above and shut WinRM off entirely

    Heads up for competitions: a scoring engine or teammate that logs in over
    Basic auth or plain HTTP with an unencrypted channel WILL stop working
    once this runs. Domain accounts using Negotiate/Kerberos keep working, and
    so do local accounts using NTLM over HTTPS. Use -WhatIf first, and keep a
    second way into the box (console/RDP) open the first time you run it.

.PARAMETER AllowedIP
    One or more IPs, ranges or CIDR blocks (e.g. 10.0.0.5, 10.0.0.0/24) that
    the Windows Remote Management firewall rules will accept connections
    from. Omit to leave the firewall scope alone.

.PARAMETER HttpsOnly
    Make HTTPS (5986) the only WinRM listener. Uses -CertThumbprint if given,
    otherwise creates a self-signed certificate for this machine's name. The
    HTTP listener is only removed once the HTTPS one exists. A matching
    firewall rule for 5986 is created, and the built-in HTTP (5985) rules are
    disabled.

.PARAMETER CertThumbprint
    Thumbprint of an existing certificate in Cert:\LocalMachine\My to bind to
    the HTTPS listener. Must have the Server Authentication EKU and a subject
    or SAN matching the name clients use. Only used with -HttpsOnly.

.PARAMETER DisableWinRM
    Stop and disable WinRM entirely: removes all listeners, disables the
    WinRM firewall rules and sets the service to Disabled. Use this on
    machines that nobody needs to manage remotely.

.EXAMPLE
    .\Secure-WinRM.ps1 -WhatIf

.EXAMPLE
    .\Secure-WinRM.ps1

.EXAMPLE
    .\Secure-WinRM.ps1 -AllowedIP 10.0.0.0/24,192.168.1.10

.EXAMPLE
    .\Secure-WinRM.ps1 -HttpsOnly -AllowedIP 10.0.0.0/24

.EXAMPLE
    .\Secure-WinRM.ps1 -DisableWinRM
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
	[string[]]$AllowedIP,
	[switch]$HttpsOnly,
	[string]$CertThumbprint,
	[switch]$DisableWinRM
)

$ErrorActionPreference = 'Stop'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
	Write-Error 'Run this script from an elevated (Administrator) PowerShell.'
	return
}

if ($CertThumbprint -and -not $HttpsOnly) {
	Write-Error '-CertThumbprint only makes sense together with -HttpsOnly.'
	return
}
if ($DisableWinRM -and ($HttpsOnly -or $AllowedIP)) {
	Write-Error '-DisableWinRM cannot be combined with -HttpsOnly or -AllowedIP.'
	return
}

function Write-Status {
	param([string]$Label, [string]$Message, [string]$Color = 'Gray')
	Write-Host ('{0,-8} {1}' -f $Label, $Message) -ForegroundColor $Color
}

function Get-WinRMRules {
	# The built-in rules live in the "Windows Remote Management" group, but
	# the group's display name is localized, so match on the rule names too.
	@(Get-NetFirewallRule -ErrorAction SilentlyContinue |
		Where-Object { $_.Name -like 'WINRM-*' -or $_.DisplayGroup -eq 'Windows Remote Management' })
}

# Sets a WSMan: setting to a wanted value, but only if it differs.
function Set-WSManSetting {
	param([string]$Path, [string]$Wanted)

	$item = Get-Item -Path "WSMan:\localhost\$Path" -ErrorAction SilentlyContinue
	if (-not $item) {
		Write-Status 'SKIP' "$Path (not present on this version of Windows)" 'DarkGray'
		return
	}
	$current = [string]$item.Value
	if ($current -eq $Wanted) {
		Write-Status 'OK' "$Path = $current" 'Green'
		return
	}
	if ($PSCmdlet.ShouldProcess("WSMan:\localhost\$Path", "change '$current' to '$Wanted'")) {
		Set-Item -Path "WSMan:\localhost\$Path" -Value $Wanted -Force
		Write-Status 'FIXED' "$Path : $current -> $Wanted" 'Yellow'
	} else {
		Write-Status 'WOULD' "$Path : $current -> $Wanted" 'Yellow'
	}
}

# ---------------------------------------------------------------------------
# -DisableWinRM: turn the whole thing off and stop
# ---------------------------------------------------------------------------
if ($DisableWinRM) {
	if ($PSCmdlet.ShouldProcess('WinRM', 'remove listeners, disable firewall rules, stop and disable the service')) {
		if ((Get-Service WinRM).Status -eq 'Running') {
			Get-ChildItem WSMan:\localhost\Listener -ErrorAction SilentlyContinue | ForEach-Object {
				$sel = @{}
				foreach ($k in $_.Keys) {
					$name, $value = $k -split '=', 2
					$sel[$name] = $value
				}
				Remove-WSManInstance -ResourceURI winrm/config/Listener -SelectorSet $sel
				Write-Status 'FIXED' "Removed listener $($_.Name)" 'Yellow'
			}
		}
		Get-WinRMRules | Disable-NetFirewallRule
		Write-Status 'FIXED' 'WinRM firewall rules disabled' 'Yellow'
		Stop-Service WinRM -Force
		Set-Service WinRM -StartupType Disabled
		Write-Status 'FIXED' 'WinRM service stopped and set to Disabled' 'Yellow'
	} else {
		Write-Status 'WOULD' 'Remove listeners, disable WinRM firewall rules, stop and disable the WinRM service' 'Yellow'
	}
	return
}

# ---------------------------------------------------------------------------
# Make sure the service is up so the WSMan: drive can be read
# ---------------------------------------------------------------------------
$svc = Get-Service WinRM
if ($svc.Status -ne 'Running') {
	Write-Status 'INFO' "WinRM service is $($svc.Status)." 'Cyan'
	if ($PSCmdlet.ShouldProcess('WinRM service', 'set to Automatic and start')) {
		Set-Service WinRM -StartupType Automatic
		Start-Service WinRM
	} else {
		Write-Status 'WOULD' 'Start the WinRM service to read its configuration; the rest of the plan below cannot be previewed.' 'Yellow'
		return
	}
}

# ---------------------------------------------------------------------------
# Back up the current config
# ---------------------------------------------------------------------------
$backup = Join-Path $PSScriptRoot ('winrm_config_backup_{0}.txt' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
if ($PSCmdlet.ShouldProcess($backup, 'back up current WinRM config')) {
	& winrm get winrm/config 2>&1 | Out-File -LiteralPath $backup -Encoding ascii
	Write-Status 'INFO' "Config backed up to $backup" 'Cyan'
}

# ---------------------------------------------------------------------------
# Service settings (inbound connections)
# ---------------------------------------------------------------------------
Write-Host "`n== Service ==" -ForegroundColor Cyan
Set-WSManSetting 'Service\AllowUnencrypted' 'false'
Set-WSManSetting 'Service\Auth\Basic' 'false'
Set-WSManSetting 'Service\Auth\CredSSP' 'false'
Set-WSManSetting 'Service\Auth\CbtHardeningLevel' 'Strict'
Set-WSManSetting 'Service\MaxConnections' '10'
Set-WSManSetting 'Service\MaxConcurrentOperationsPerUser' '15'
Set-WSManSetting 'MaxConcurrentUsers' '5'
Set-WSManSetting 'Shell\MaxShellsPerUser' '5'
Set-WSManSetting 'Shell\MaxProcessesPerShell' '25'
Set-WSManSetting 'Shell\IdleTimeout' '300000'

# ---------------------------------------------------------------------------
# Client settings (outbound connections made from this machine)
# ---------------------------------------------------------------------------
Write-Host "`n== Client ==" -ForegroundColor Cyan
Set-WSManSetting 'Client\AllowUnencrypted' 'false'
Set-WSManSetting 'Client\Auth\Basic' 'false'
Set-WSManSetting 'Client\Auth\Digest' 'false'
Set-WSManSetting 'Client\Auth\CredSSP' 'false'
Set-WSManSetting 'Client\TrustedHosts' ''

# ---------------------------------------------------------------------------
# HTTPS-only listener
# ---------------------------------------------------------------------------
if ($HttpsOnly) {
	Write-Host "`n== HTTPS listener ==" -ForegroundColor Cyan

	$hasHttps = @(Get-ChildItem WSMan:\localhost\Listener -ErrorAction SilentlyContinue |
		Where-Object { $_.Keys -contains 'Transport=HTTPS' }).Count -gt 0

	if ($hasHttps) {
		Write-Status 'OK' 'HTTPS listener already exists' 'Green'
	} else {
		$thumb = $CertThumbprint
		$hostName = [System.Net.Dns]::GetHostEntry('').HostName
		if (-not $thumb) {
			if ($PSCmdlet.ShouldProcess("Cert:\LocalMachine\My", "create self-signed certificate for $hostName")) {
				$cert = New-SelfSignedCertificate -DnsName $hostName, $env:COMPUTERNAME `
					-CertStoreLocation Cert:\LocalMachine\My `
					-NotAfter (Get-Date).AddYears(1)
				$thumb = $cert.Thumbprint
				Write-Status 'FIXED' "Created self-signed certificate $thumb for $hostName" 'Yellow'
			} else {
				$thumb = '<new self-signed cert>'
				Write-Status 'WOULD' "Create self-signed certificate for $hostName" 'Yellow'
			}
		} elseif (-not (Test-Path "Cert:\LocalMachine\My\$thumb")) {
			Write-Error "No certificate with thumbprint $thumb in Cert:\LocalMachine\My."
			return
		}

		if ($PSCmdlet.ShouldProcess('WinRM', "create HTTPS listener on 5986 with certificate $thumb")) {
			New-WSManInstance -ResourceURI winrm/config/Listener `
				-SelectorSet @{ Address = '*'; Transport = 'HTTPS' } `
				-ValueSet @{ Hostname = $hostName; CertificateThumbprint = $thumb } | Out-Null
			$hasHttps = $true
			Write-Status 'FIXED' 'HTTPS listener created on 5986' 'Yellow'
		} else {
			Write-Status 'WOULD' 'Create HTTPS listener on 5986' 'Yellow'
		}
	}

	# Never remove the HTTP listener unless HTTPS is confirmed to exist.
	if ($hasHttps) {
		$http = @(Get-ChildItem WSMan:\localhost\Listener -ErrorAction SilentlyContinue |
			Where-Object { $_.Keys -contains 'Transport=HTTP' })
		foreach ($l in $http) {
			if ($PSCmdlet.ShouldProcess($l.Name, 'remove HTTP listener')) {
				$sel = @{}
				foreach ($k in $l.Keys) {
					$name, $value = $k -split '=', 2
					$sel[$name] = $value
				}
				Remove-WSManInstance -ResourceURI winrm/config/Listener -SelectorSet $sel
				Write-Status 'FIXED' "Removed HTTP listener $($l.Name)" 'Yellow'
			} else {
				Write-Status 'WOULD' "Remove HTTP listener $($l.Name)" 'Yellow'
			}
		}
	}

	# Firewall: open 5986, close 5985.
	$httpsRule = Get-NetFirewallRule -Name 'WinRM-HTTPS-In' -ErrorAction SilentlyContinue
	if (-not $httpsRule) {
		if ($PSCmdlet.ShouldProcess('Windows Firewall', 'create inbound rule for TCP 5986')) {
			New-NetFirewallRule -Name 'WinRM-HTTPS-In' -DisplayName 'WinRM over HTTPS (5986)' `
				-Direction Inbound -Protocol TCP -LocalPort 5986 -Action Allow -Profile Any | Out-Null
			Write-Status 'FIXED' 'Firewall rule created for TCP 5986' 'Yellow'
		} else {
			Write-Status 'WOULD' 'Create firewall rule for TCP 5986' 'Yellow'
		}
	} else {
		Write-Status 'OK' 'Firewall rule for 5986 exists' 'Green'
	}
	$httpRules = @(Get-WinRMRules | Where-Object { $_.Name -ne 'WinRM-HTTPS-In' -and $_.Enabled -eq 'True' })
	foreach ($r in $httpRules) {
		if ($PSCmdlet.ShouldProcess($r.DisplayName, 'disable firewall rule')) {
			Disable-NetFirewallRule -Name $r.Name
			Write-Status 'FIXED' "Disabled firewall rule '$($r.DisplayName)'" 'Yellow'
		} else {
			Write-Status 'WOULD' "Disable firewall rule '$($r.DisplayName)'" 'Yellow'
		}
	}
}

# ---------------------------------------------------------------------------
# Firewall scope
# ---------------------------------------------------------------------------
if ($AllowedIP) {
	Write-Host "`n== Firewall scope ==" -ForegroundColor Cyan
	$rules = @(Get-WinRMRules | Where-Object { $_.Direction -eq 'Inbound' -and $_.Enabled -eq 'True' })
	if ($rules.Count -eq 0) {
		Write-Status 'INFO' 'No enabled inbound WinRM firewall rules to scope.' 'Cyan'
	}
	foreach ($r in $rules) {
		if ($PSCmdlet.ShouldProcess($r.DisplayName, "limit remote addresses to $($AllowedIP -join ', ')")) {
			Set-NetFirewallRule -Name $r.Name -RemoteAddress $AllowedIP
			Write-Status 'FIXED' "'$($r.DisplayName)' now accepts only $($AllowedIP -join ', ')" 'Yellow'
		} else {
			Write-Status 'WOULD' "'$($r.DisplayName)' accept only $($AllowedIP -join ', ')" 'Yellow'
		}
	}
}

# ---------------------------------------------------------------------------
# Report-only checks
# ---------------------------------------------------------------------------
Write-Host "`n== Review (not changed) ==" -ForegroundColor Cyan

Write-Host 'Listeners:'
Get-ChildItem WSMan:\localhost\Listener -ErrorAction SilentlyContinue | ForEach-Object {
	$transport = ($_.Keys | Where-Object { $_ -like 'Transport=*' }) -replace '^Transport=', ''
	$port = (Get-ChildItem $_.PSPath | Where-Object Name -eq 'Port').Value
	Write-Host "  $transport on port $port"
}

Write-Host 'Who can open a PowerShell remoting session:'
Get-PSSessionConfiguration -ErrorAction SilentlyContinue |
	Where-Object { $_.Name -like 'Microsoft.PowerShell*' -or $_.Name -eq 'microsoft.powershell32' } |
	ForEach-Object {
		Write-Host "  $($_.Name): $($_.Permission)"
	}
Write-Host '  (Anything other than BUILTIN\Administrators / Remote Management Users'
Write-Host '   deserves a look. Change with: Set-PSSessionConfiguration -Name <name> -ShowSecurityDescriptorUI)'

$members = @(Get-LocalGroupMember -Group 'Remote Management Users' -ErrorAction SilentlyContinue)
Write-Host "Remote Management Users members: $(if ($members.Count) { ($members.Name -join ', ') } else { '(none)' })"

$tokenFilter = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' `
	-Name LocalAccountTokenFilterPolicy -ErrorAction SilentlyContinue
if ($tokenFilter -and $tokenFilter.LocalAccountTokenFilterPolicy -eq 1) {
	Write-Status 'WARN' 'LocalAccountTokenFilterPolicy = 1: local admin accounts get full remote admin rights. Set to 0 unless you need it.' 'Red'
}

Write-Host "`nDone. Verify with: winrm get winrm/config" -ForegroundColor Cyan
