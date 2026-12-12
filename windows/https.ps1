# ado-lab: add an HTTPS binding (self-signed, 5 years) to the Azure DevOps IIS site.
# The Linux agent refuses Basic auth over plain http. Idempotent. Arg: server IP.
$ErrorActionPreference = 'Stop'
$ip = $args[0]
Import-Module WebAdministration
$site = (Get-Website | Where-Object { $_.Name -like 'Azure DevOps Server*' -or $_.Name -like 'Team Foundation Server*' } | Select-Object -First 1).Name
if (-not $site) { $site = (Get-Website | Where-Object Name -ne 'Default Web Site' | Select-Object -First 1).Name }
if (-not $site) { throw 'Azure DevOps IIS site not found' }
$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.FriendlyName -eq 'ado-lab' -and $_.NotAfter -gt (Get-Date).AddDays(30) } | Select-Object -First 1
if (-not $cert) {
  $cn = $env:COMPUTERNAME
  $cert = New-SelfSignedCertificate -CertStoreLocation Cert:\LocalMachine\My -FriendlyName 'ado-lab' -Subject "CN=$cn" `
    -TextExtension @("2.5.29.17={text}DNS=$cn&DNS=$($cn.ToLower())&IPAddress=$ip") -NotAfter (Get-Date).AddYears(5) -KeyExportPolicy Exportable
}
if (-not (Get-WebBinding -Name $site -Protocol https -Port 443)) { New-WebBinding -Name $site -Protocol https -Port 443 -IPAddress '*' }
Remove-Item 'IIS:\SslBindings\0.0.0.0!443' -ErrorAction SilentlyContinue
(Get-WebBinding -Name $site -Protocol https -Port 443).AddSslCertificate($cert.Thumbprint, 'My')
if (-not (Get-NetFirewallRule -DisplayName 'ado-lab HTTPS 443' -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -DisplayName 'ado-lab HTTPS 443' -Protocol TCP -LocalPort 443 -Direction Inbound -Action Allow | Out-Null
}
"https OK on site '$site', cert $($cert.Thumbprint)"
