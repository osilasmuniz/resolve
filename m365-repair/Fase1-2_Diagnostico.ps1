#Requires -Version 5.1
<#
.SYNOPSIS
  Fase 1-2: Diagnostico integral (SOLO LECTURA) + respaldo preventivo de autenticacion M365 / nuevo Outlook.

.NOTES
  - No modifica configuracion, no borra nada, no toca TPM/NGC/BitLocker.
  - Unica accion con efecto: crea un punto de restauracion (si Windows lo permite).
  - No guarda contrasenas, tokens ni claves de recuperacion (BitLocker: solo estado).
  - Ejecutar en la sesion de Windows de Silas (el usuario afectado), en PowerShell
    "Ejecutar como administrador" CON LA MISMA CUENTA. Si se eleva con otra cuenta,
    el script lo detecta y lo advierte (HKCU/LOCALAPPDATA serian de otro perfil).
#>

$ErrorActionPreference = 'Continue'
$ts   = Get-Date -Format 'yyyyMMdd_HHmmss'
$Root = 'C:\IT-Diagnostics\Microsoft365-Repair'
$Out  = Join-Path $Root $ts
New-Item -ItemType Directory -Path $Out -Force | Out-Null
New-Item -ItemType Directory -Path "$Out\Eventos","$Out\Registro","$Out\Estado" -Force | Out-Null
Start-Transcript -Path "$Out\Registro_Ejecucion.log" -Append | Out-Null

$Txt    = "$Out\Diagnostico_Inicial.txt"
$Matrix = New-Object System.Collections.Generic.List[object]
$Errors = New-Object System.Collections.Generic.List[object]

function Section($t) { "`r`n==== $t ====" | Tee-Object -FilePath $Txt -Append }
function W($o)       { ($o | Out-String -Width 250) | Tee-Object -FilePath $Txt -Append }
function Add-M($Comp, $Estado, $Error_, $Evidencia, $Reparacion) {
  # Estado: OK / ADVERTENCIA / FALLO
  $Matrix.Add([pscustomobject]@{
    Componente = $Comp; Estado = $Estado; ErrorDetectado = $Error_
    Evidencia = $Evidencia; ReparacionRecomendada = $Reparacion; ResultadoPosterior = 'Pendiente'
  })
}

# ---------------------------------------------------------------- 1. Sistema / usuario
Section 'SISTEMA OPERATIVO'
$os = Get-CimInstance Win32_OperatingSystem
$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$lastBoot = $os.LastBootUpTime
W ([pscustomobject]@{
  Edicion = $os.Caption; Version = $cv.DisplayVersion; Build = "$($cv.CurrentBuild).$($cv.UBR)"
  Arquitectura = $os.OSArchitecture; UltimoArranque = $lastBoot; Equipo = $env:COMPUTERNAME })

Section 'USUARIO Y PRIVILEGIOS'
$me      = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal $me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$console = (Get-CimInstance Win32_ComputerSystem).UserName
$sameUser = ($console -eq $me.Name)
W ([pscustomobject]@{ UsuarioScript = $me.Name; SID = $me.User.Value; Elevado = $isAdmin
  UsuarioConsola = $console; MismoUsuario = $sameUser; Perfil = $env:USERPROFILE; LocalAppData = $env:LOCALAPPDATA })
if (-not $sameUser) {
  Add-M 'Contexto de ejecucion' 'FALLO' 'Script ejecutado con otra cuenta' "Consola=$console; Script=$($me.Name)" 'Repetir desde la sesion de Silas con "Ejecutar como administrador" de su propia cuenta'
} else { Add-M 'Contexto de ejecucion' 'OK' '' "Usuario $($me.Name), elevado=$isAdmin" '' }
if (-not $isAdmin) { Add-M 'Privilegios' 'ADVERTENCIA' 'Sin elevacion' 'TPM/BitLocker/punto de restauracion no se podran consultar' 'Ejecutar como administrador' }

Section 'USUARIO DE PRUEBA SilasTest'
$st = Get-LocalUser -Name 'SilasTest' -ErrorAction SilentlyContinue
if ($st) { W ($st | Select-Object Name, Enabled, LastLogon, PasswordLastSet); Add-M 'Usuario SilasTest' 'OK' '' "Existe (Enabled=$($st.Enabled), LastLogon=$($st.LastLogon))" 'Usar para Fase 7 si es necesario' }
else     { W 'NO existe.'; Add-M 'Usuario SilasTest' 'ADVERTENCIA' 'No fue creado' 'Get-LocalUser sin resultado' 'Crear solo si se llega a la Fase 7' }

# ---------------------------------------------------------------- 2. Reinicio pendiente / Windows Update
Section 'REINICIO PENDIENTE / WINDOWS UPDATE'
$pend = [ordered]@{
  CBS_RebootPending = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
  WU_RebootRequired = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
  PendingFileRename = [bool](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue)
}
W ([pscustomobject]$pend)
W (Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 8 HotFixID, Description, InstalledOn)
W (Get-Service wuauserv, UsoSvc, BITS -ErrorAction SilentlyContinue | Select-Object Name, Status, StartType)
if ($pend.Values -contains $true) { Add-M 'Reinicio pendiente' 'ADVERTENCIA' 'Hay reinicio pendiente' (($pend.GetEnumerator() | ? Value | % Key) -join ', ') 'Reiniciar antes de reparar' }
else { Add-M 'Reinicio pendiente' 'OK' '' 'Sin claves de reinicio pendiente' '' }

# ---------------------------------------------------------------- 3. Hora / NTP
Section 'HORA, ZONA HORARIA, NTP'
W (Get-TimeZone | Select-Object Id, DisplayName)
W (w32tm /query /status 2>&1)
$skew = $null
try {
  $r = Invoke-WebRequest -Uri 'https://login.microsoftonline.com/common/v2.0/.well-known/openid-configuration' -UseBasicParsing -TimeoutSec 20
  $srv = [datetime]::Parse($r.Headers['Date']).ToUniversalTime()
  $skew = [math]::Round(((Get-Date).ToUniversalTime() - $srv).TotalSeconds)
  W "Desfase con servidor Microsoft (segundos): $skew"
} catch { W "No se pudo medir desfase: $($_.Exception.Message)" }
if ($skew -ne $null -and [math]::Abs($skew) -gt 300) { Add-M 'Reloj del sistema' 'FALLO' "Desfase $skew s" 'Header Date de login.microsoftonline.com' 'w32tm /resync' }
elseif ($skew -ne $null) { Add-M 'Reloj del sistema' 'OK' '' "Desfase $skew s" '' }

# ---------------------------------------------------------------- 4. Red: DNS, proxy, HTTPS/TLS
Section 'DNS'
W (Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object ServerAddresses | Select-Object InterfaceAlias, ServerAddresses)
Section 'PROXY'
W (netsh winhttp show proxy)
W (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' | Select-Object ProxyEnable, ProxyServer, AutoConfigURL)

Section 'HTTPS / TLS HACIA ENDPOINTS DE AUTENTICACION'
$endpoints = 'login.microsoftonline.com','login.microsoft.com','login.live.com','aadcdn.msftauth.net',
             'enterpriseregistration.windows.net','device.login.microsoftonline.com','outlook.office.com',
             'outlook.office365.com','graph.microsoft.com','officeclient.microsoft.com'
$netRows = foreach ($h in $endpoints) {
  $dns = $null; $code = $null; $err = ''
  try { $dns = (Resolve-DnsName $h -ErrorAction Stop | Where-Object IPAddress | Select-Object -First 1).IPAddress } catch { $err = "DNS: $($_.Exception.Message)" }
  try { $code = (Invoke-WebRequest -Uri "https://$h/" -UseBasicParsing -TimeoutSec 20 -MaximumRedirection 0 -ErrorAction Stop).StatusCode }
  catch { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } else { $err += " HTTPS: $($_.Exception.Message)" } }
  [pscustomobject]@{ Host = $h; IP = $dns; HTTP = $code; Error = $err.Trim() }
}
W $netRows
$netRows | Export-Csv "$Out\Estado\Conectividad.csv" -NoTypeInformation -Encoding UTF8
$bad = $netRows | Where-Object { -not $_.HTTP }
if ($bad) { Add-M 'Conectividad HTTPS/TLS' 'FALLO' 'Endpoints sin respuesta TLS' (($bad.Host) -join ', ') 'Revisar proxy/firewall/antivirus con inspeccion TLS' }
else { Add-M 'Conectividad HTTPS/TLS' 'OK' '' "$($netRows.Count) endpoints responden por HTTPS" '' }

Section 'CERTIFICADOS RAIZ (por nombre, sin modificar)'
$roots = Get-ChildItem Cert:\LocalMachine\Root
$need  = 'DigiCert Global Root G2','DigiCert Global Root CA','Microsoft RSA Root Certificate Authority 2017','Microsoft ECC Root Certificate Authority 2017'
$rootRows = foreach ($n in $need) { $c = $roots | Where-Object Subject -like "*CN=$n*" | Select-Object -First 1
  [pscustomobject]@{ Raiz = $n; Presente = [bool]$c; Vence = $c.NotAfter } }
W $rootRows; W "Total raices en LocalMachine\Root: $($roots.Count)"
# Nota: Windows descarga raices bajo demanda; una ausencia aqui es advertencia, no fallo.
if ($rootRows | ? { -not $_.Presente }) { Add-M 'Certificados raiz' 'ADVERTENCIA' 'Alguna raiz no presente localmente' (($rootRows | ? { -not $_.Presente }).Raiz -join ', ') 'Verificar solo si hay errores TLS' }
else { Add-M 'Certificados raiz' 'OK' '' 'Raices Microsoft/DigiCert presentes' '' }

# ---------------------------------------------------------------- 5. TPM / BitLocker (sin claves)
Section 'TPM'
if ($isAdmin) {
  $tpm = Get-Tpm
  W ($tpm | Select-Object TpmPresent, TpmReady, TpmEnabled, TpmActivated, TpmOwned, RestartPending, ManufacturerIdTxt, ManufacturerVersion, LockedOut, LockoutCount, AutoProvisioning)
  $tpm | Select-Object * | Export-Csv "$Out\Estado\TPM.csv" -NoTypeInformation -Encoding UTF8
  if (-not $tpm.TpmReady -or $tpm.LockedOut -or $tpm.RestartPending) { Add-M 'TPM' 'ADVERTENCIA' "Ready=$($tpm.TpmReady) LockedOut=$($tpm.LockedOut) RestartPending=$($tpm.RestartPending)" 'Get-Tpm' 'NO ejecutar Clear-Tpm; reiniciar si RestartPending' }
  else { Add-M 'TPM' 'OK' '' 'Ready, sin bloqueo, sin reinicio pendiente' '' }
  Section 'BITLOCKER (solo estado)'
  W (Get-BitLockerVolume -ErrorAction SilentlyContinue | Select-Object MountPoint, VolumeStatus, ProtectionStatus, EncryptionPercentage)
} else { W 'Omitido: requiere elevacion.' }

# ---------------------------------------------------------------- 6. Paquetes AppX (contexto del usuario)
Section 'PAQUETES APPX DEL USUARIO'
$pkgNames = 'Microsoft.AAD.BrokerPlugin','Microsoft.Windows.CloudExperienceHost','Microsoft.AccountsControl',
            'Microsoft.OutlookForWindows','Microsoft.WindowsStore','Microsoft.DesktopAppInstaller','Microsoft.Win32WebViewHost'
$pk = foreach ($n in $pkgNames) {
  $p = Get-AppxPackage -Name $n -ErrorAction SilentlyContinue | Select-Object -First 1
  [pscustomobject]@{ Paquete = $n; Version = $p.Version; Status = $p.Status; PackageFamilyName = $p.PackageFamilyName }
}
W $pk
foreach ($p in $pk) {
  if (-not $p.Version) { Add-M $p.Paquete 'FALLO' 'No registrado para este usuario' 'Get-AppxPackage' 'Re-registrar (Fase 3)' }
  elseif ($p.Status -ne 'Ok') { Add-M $p.Paquete 'FALLO' "Status=$($p.Status)" 'Get-AppxPackage' 'Re-registrar/reparar (Fase 3)' }
  else { Add-M $p.Paquete 'OK' '' "v$($p.Version)" '' }
}
Get-AppxPackage | Select-Object Name, Version, Status, PackageFamilyName | Export-Csv "$Out\Estado\Inventario_AppX.csv" -NoTypeInformation -Encoding UTF8

Section 'WEBVIEW2 RUNTIME'
$wv = Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue
W "WebView2: $($wv.pv)"
if ($wv.pv) { Add-M 'Edge WebView2' 'OK' '' "v$($wv.pv)" '' } else { Add-M 'Edge WebView2' 'ADVERTENCIA' 'No encontrado en HKLM (puede estar por usuario)' 'Registro EdgeUpdate' 'Verificar en Aplicaciones instaladas' }

Section 'INVENTARIO DE APLICACIONES (Win32)'
$apps = Get-ItemProperty 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
  Where-Object DisplayName | Select-Object DisplayName, DisplayVersion, Publisher
$apps | Sort-Object DisplayName | Export-Csv "$Out\Estado\Inventario_Win32.csv" -NoTypeInformation -Encoding UTF8
W ($apps | Where-Object DisplayName -match 'Office|Microsoft 365|OneDrive|Teams|WebView2' | Sort-Object DisplayName)

# ---------------------------------------------------------------- 7. Servicios
Section 'SERVICIOS DE AUTENTICACION / CRIPTOGRAFIA'
$svc = 'TokenBroker','wlidsvc','CryptSvc','KeyIso','NgcSvc','NgcCtnrSvc','VaultSvc','AppXSvc','StateRepository','ClipSVC','InstallService','W32Time','Dnscache','TrkWks'
$svcRows = Get-Service $svc -ErrorAction SilentlyContinue | Select-Object Name, DisplayName, Status, StartType
W $svcRows
$svcRows | Export-Csv "$Out\Estado\Servicios.csv" -NoTypeInformation -Encoding UTF8
foreach ($s in $svcRows | Where-Object { $_.StartType -eq 'Disabled' }) { Add-M "Servicio $($s.Name)" 'FALLO' 'Deshabilitado' 'Get-Service' 'Restaurar tipo de inicio por defecto' }
Add-M 'Servicios autenticacion' 'OK' '' ("TokenBroker=" + ($svcRows | ? Name -eq TokenBroker).Status + "; wlidsvc=" + ($svcRows | ? Name -eq wlidsvc).Status + "; CryptSvc=" + ($svcRows | ? Name -eq CryptSvc).Status) ''

# ---------------------------------------------------------------- 8. Entra ID / WAM
Section 'DSREGCMD /STATUS'
$ds = dsregcmd /status 2>&1
$ds | Out-File "$Out\Estado\dsregcmd_status.txt" -Encoding UTF8
W ($ds | Select-String 'AzureAdJoined|EnterpriseJoined|DomainJoined|WorkplaceJoined|WamDefaultSet|WamDefaultAuthority|AzureAdPrt |TenantName|WorkplaceTenantName|NgcSet|DeviceAuthStatus|Diagnostic|Error|Attempt')

Section 'CUENTAS PROFESIONALES/EDUCATIVAS (registro, solo nombres)'
$aad = Get-ChildItem 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\WorkplaceJoin\AADNGC' -ErrorAction SilentlyContinue
W "Claves WorkplaceJoin\AADNGC: $(@($aad).Count)"
$wpj = Get-ChildItem 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\WorkplaceJoin\JoinInfo' -ErrorAction SilentlyContinue
W "Claves WorkplaceJoin\JoinInfo (WPJ residual): $(@($wpj).Count)"
if (@($wpj).Count -gt 0 -and ($ds -match 'WorkplaceJoined\s*:\s*NO')) {
  Add-M 'Workplace Join (WPJ)' 'FALLO' 'Registro WPJ residual con WorkplaceJoined=NO' 'HKCU WorkplaceJoin\JoinInfo vs dsregcmd' 'Quitar cuenta laboral en Configuracion > Cuentas > Acceso a trabajo o escuela (Fase 3)'
}

Section 'CREDENCIALES ALMACENADAS (solo destino, sin secretos)'
$ck = cmdkey /list 2>&1 | Select-String 'Target:|Destino:' | ForEach-Object { $_.ToString().Trim() }
$ck | Out-File "$Out\Estado\Credenciales_destinos.txt" -Encoding UTF8
W ($ck | Where-Object { $_ -match 'MicrosoftOffice|microsoftonline|OneDrive|SharePoint|ADAL|MSAL|live|outlook' })

Section 'REGISTRO: IDENTIDAD DE OFFICE (export de respaldo)'
foreach ($k in 'HKCU\Software\Microsoft\Office\16.0\Common\Identity','HKCU\Software\Microsoft\IdentityCRL','HKCU\Software\Microsoft\Windows NT\CurrentVersion\WorkplaceJoin') {
  $f = Join-Path "$Out\Registro" (($k -replace '[\\: ]','_') + '.reg')
  reg export $k $f /y 2>&1 | Out-Null
  W "$k -> $(if (Test-Path $f) {'exportado'} else {'no existe'})"
}
W (Get-ItemProperty 'HKCU:\Software\Microsoft\Office\16.0\Common\Identity' -ErrorAction SilentlyContinue | Select-Object EnableADAL, DisableADALatopWAMOverride, DisableAADWAM, DisableMSAWAM)
$idp = Get-ItemProperty 'HKCU:\Software\Microsoft\Office\16.0\Common\Identity' -ErrorAction SilentlyContinue
if ($idp.DisableAADWAM -or $idp.DisableADALatopWAMOverride) { Add-M 'Politica WAM Office' 'ADVERTENCIA' 'Hay overrides que desactivan WAM' 'HKCU Office Identity' 'No soportado por Microsoft; revisar origen antes de quitar' }

# ---------------------------------------------------------------- 9. Directorios de identidad
Section 'DIRECTORIOS DE IDENTIDAD (listado, tamano, propietario)'
$dirs = @(
  "$env:LOCALAPPDATA\Microsoft\OneAuth",
  "$env:LOCALAPPDATA\Microsoft\IdentityCache",
  "$env:LOCALAPPDATA\Microsoft\TokenBroker",
  "$env:LOCALAPPDATA\Packages\Microsoft.AAD.BrokerPlugin_cw5n1h2txyewy",
  "$env:LOCALAPPDATA\Packages\Microsoft.AAD.BrokerPlugin_cw5n1h2txyewy\AC\TokenBroker\Accounts",
  "$env:LOCALAPPDATA\Packages\Microsoft.OutlookForWindows_8wekyb3d8bbwe",
  "$env:APPDATA\Microsoft\Crypto\Keys",
  "$env:APPDATA\Microsoft\Protect"
)
# Incluir respaldos previos por renombrado (p.ej. Accounts.bak)
$dirs += Get-ChildItem "$env:LOCALAPPDATA\Packages\Microsoft.AAD.BrokerPlugin_cw5n1h2txyewy\AC\TokenBroker" -Directory -ErrorAction SilentlyContinue | Where-Object Name -ne 'Accounts' | ForEach-Object FullName
$dirRows = foreach ($d in $dirs) {
  if (Test-Path $d) {
    $files = Get-ChildItem $d -Recurse -File -Force -ErrorAction SilentlyContinue
    $acl = Get-Acl $d -ErrorAction SilentlyContinue
    [pscustomobject]@{ Ruta = $d; Existe = $true; Archivos = @($files).Count
      MB = [math]::Round((($files | Measure-Object Length -Sum).Sum)/1MB, 2)
      Modificado = (Get-Item $d -Force).LastWriteTime; Propietario = $acl.Owner
      UsuarioTieneFullControl = [bool]($acl.Access | ? { $_.IdentityReference.Value -eq $me.Name -and $_.FileSystemRights -match 'FullControl' }) }
  } else { [pscustomobject]@{ Ruta = $d; Existe = $false } }
}
W ($dirRows | Format-Table -AutoSize)
$dirRows | Export-Csv "$Out\Estado\Directorios_a_intervenir.csv" -NoTypeInformation -Encoding UTF8
foreach ($r in $dirRows | ? { $_.Existe -and $_.Propietario -and $_.Propietario -notmatch [regex]::Escape($env:USERNAME) -and $_.Ruta -notmatch 'Packages' }) {
  Add-M "Permisos $($r.Ruta)" 'ADVERTENCIA' "Propietario $($r.Propietario)" 'Get-Acl' 'Revisar ACL (no cambiar sin evidencia)'
}

Section 'PROCESOS QUE PUEDEN BLOQUEAR LAS CACHES'
$procs = Get-Process -Name olk, OUTLOOK, WINWORD, EXCEL, POWERPNT, ms-teams, Teams, OneDrive, msedgewebview2, Microsoft.AAD.BrokerPlugin, BackgroundTaskHost -ErrorAction SilentlyContinue
W ($procs | Group-Object Name | Select-Object Name, Count)

# ---------------------------------------------------------------- 10. Eventos
Section 'EVENTOS (ultimos 14 dias)'
$since = (Get-Date).AddDays(-14)
$logs  = 'Microsoft-Windows-AAD/Operational','Microsoft-Windows-AAD/Analytic','Microsoft-Windows-User Device Registration/Admin',
         'Microsoft-Windows-AppModel-Runtime/Admin','Microsoft-Windows-AppXDeploymentServer/Operational',
         'Microsoft-Windows-HelloForBusiness/Operational','Microsoft-Windows-CAPI2/Operational','Microsoft-Windows-Crypto-DPAPI/Operational'
$pattern = 'AADSTS\d+|0x[0-9A-Fa-f]{8}|invalid_grant|Keyset does not exist'
foreach ($l in $logs) {
  $ev = Get-WinEvent -FilterHashtable @{ LogName = $l; StartTime = $since; Level = 1,2,3 } -ErrorAction SilentlyContinue
  if (-not $ev) { W "$l : sin eventos de error/advertencia"; continue }
  $rows = $ev | Select-Object TimeCreated, Id, LevelDisplayName, ProviderName,
           @{n='DespuesUltimoArranque'; e={ $_.TimeCreated -gt $lastBoot }},
           @{n='Codigos'; e={ (([regex]::Matches($_.Message, $pattern) | % Value) | Select-Object -Unique) -join ' ' }},
           @{n='Mensaje'; e={ ($_.Message -replace '\s+',' ').Substring(0, [math]::Min(600, ($_.Message -replace '\s+',' ').Length)) }}
  $rows | Export-Csv ("$Out\Eventos\" + ($l -replace '[\\/ ]','_') + '.csv') -NoTypeInformation -Encoding UTF8
  W "$l : $(@($rows).Count) eventos ($(@($rows | ? DespuesUltimoArranque).Count) despues del ultimo arranque)"
  foreach ($r in $rows | ? Codigos) {
    foreach ($c in $r.Codigos -split ' ') { $Errors.Add([pscustomobject]@{ Log = $l; Codigo = $c; Fecha = $r.TimeCreated; EventId = $r.Id; DespuesUltimoArranque = $r.DespuesUltimoArranque }) }
  }
}
# TPM / KSP en el registro System
$tpmEv = Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since; ProviderName = 'Microsoft-Windows-TPM-WMI','TPM' } -ErrorAction SilentlyContinue
$tpmEv | Select-Object TimeCreated, Id, LevelDisplayName, ProviderName, @{n='Mensaje'; e={ ($_.Message -replace '\s+',' ') }} |
  Export-Csv "$Out\Eventos\System_TPM.csv" -NoTypeInformation -Encoding UTF8
W "Eventos TPM en System: $(@($tpmEv).Count)"
# Errores de aplicacion (Outlook / broker / WebView2)
$appErr = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $since; Id = 1000, 1001, 1002 } -ErrorAction SilentlyContinue |
  Where-Object { $_.Message -match 'olk|outlook|AAD.BrokerPlugin|msedgewebview2|TokenBroker|BackgroundTaskHost' }
$appErr | Select-Object TimeCreated, Id, ProviderName, @{n='Mensaje'; e={ ($_.Message -replace '\s+',' ').Substring(0, [math]::Min(500, ($_.Message -replace '\s+',' ').Length)) }} |
  Export-Csv "$Out\Eventos\Application_Errores_Apps.csv" -NoTypeInformation -Encoding UTF8
W "Errores de aplicacion relacionados: $(@($appErr).Count)"

# Resumen de codigos: historico vs actual (respuesta directa a la pregunta 3 del encargo)
Section 'RESUMEN DE CODIGOS DE ERROR: HISTORICO vs DESPUES DEL ULTIMO ARRANQUE'
$sum = $Errors | Group-Object Codigo | ForEach-Object {
  [pscustomobject]@{ Codigo = $_.Name; Total = $_.Count
    DespuesUltimoArranque = @($_.Group | ? DespuesUltimoArranque).Count
    Primero = ($_.Group | Sort-Object Fecha | Select-Object -First 1).Fecha
    Ultimo  = ($_.Group | Sort-Object Fecha | Select-Object -Last 1).Fecha }
} | Sort-Object DespuesUltimoArranque, Total -Descending
W $sum
$sum | Export-Csv "$Out\Errores_Detectados.csv" -NoTypeInformation -Encoding UTF8
$watch = 'AADSTS50173','0x80090016','0xCAA50121','0xCAA90056','0xCAA20003','0x8AA9004C','invalid_grant'
foreach ($c in $watch) {
  $hit = $sum | ? Codigo -eq $c
  if (-not $hit) { Add-M "Error $c" 'OK' '' 'Sin ocurrencias en 14 dias' '' }
  elseif ($hit.DespuesUltimoArranque -gt 0) { Add-M "Error $c" 'FALLO' 'ACTIVO (ocurre despues del ultimo arranque)' "Total=$($hit.Total); Ultimo=$($hit.Ultimo)" 'Ver Fase 3' }
  else { Add-M "Error $c" 'ADVERTENCIA' 'Solo historico' "Ultimo=$($hit.Ultimo)" 'Confirmar tras reproducir el inicio de sesion' }
}

# ---------------------------------------------------------------- FASE 2: respaldo / punto de restauracion
Section 'FASE 2: PUNTO DE RESTAURACION'
if ($isAdmin) {
  try {
    Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
    Checkpoint-Computer -Description "M365-Repair $ts" -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
    W 'Punto de restauracion creado.'; Add-M 'Punto de restauracion' 'OK' '' "M365-Repair $ts" ''
  } catch { W "No creado: $($_.Exception.Message)"; Add-M 'Punto de restauracion' 'ADVERTENCIA' 'No creado' $_.Exception.Message 'Continuar solo con reparaciones reversibles (renombrado)' }
} else { Add-M 'Punto de restauracion' 'ADVERTENCIA' 'No creado (sin elevacion)' '' 'Ejecutar como administrador' }

# ---------------------------------------------------------------- Salidas: matriz CSV + HTML
$Matrix | Export-Csv "$Out\Matriz_Diagnostico.csv" -NoTypeInformation -Encoding UTF8
$color = @{ OK = '#1e7d32'; ADVERTENCIA = '#b7791f'; FALLO = '#c62828' }
$rowsHtml = ($Matrix | ForEach-Object {
  "<tr><td>$([Net.WebUtility]::HtmlEncode($_.Componente))</td><td style='color:#fff;background:$($color[$_.Estado]);text-align:center'>$($_.Estado)</td><td>$([Net.WebUtility]::HtmlEncode($_.ErrorDetectado))</td><td>$([Net.WebUtility]::HtmlEncode($_.Evidencia))</td><td>$([Net.WebUtility]::HtmlEncode($_.ReparacionRecomendada))</td><td>$($_.ResultadoPosterior)</td></tr>"
}) -join "`n"
@"
<!DOCTYPE html><html lang="es"><head><meta charset="utf-8"><title>Diagnostico inicial M365 - $env:COMPUTERNAME - $ts</title>
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#222}table{border-collapse:collapse;width:100%}
td,th{border:1px solid #ccc;padding:6px 8px;vertical-align:middle;font-size:13px}th{background:#f2f2f2;text-align:left}</style></head><body>
<h1>Diagnostico inicial - Microsoft 365 / nuevo Outlook</h1>
<p>Equipo: $env:COMPUTERNAME &middot; Usuario: $($me.Name) &middot; Windows $($cv.DisplayVersion) build $($cv.CurrentBuild).$($cv.UBR) &middot; Ultimo arranque: $lastBoot</p>
<table><tr><th>Componente</th><th>Estado</th><th>Error detectado</th><th>Evidencia</th><th>Reparacion recomendada</th><th>Resultado posterior</th></tr>
$rowsHtml</table><p>Respaldos y evidencias: $Out</p></body></html>
"@ | Out-File "$Out\Diagnostico_Inicial.html" -Encoding UTF8

Stop-Transcript | Out-Null
Write-Host "`nListo. Carpeta de resultados: $Out" -ForegroundColor Green
Write-Host 'Comparta: Diagnostico_Inicial.txt, Errores_Detectados.csv y Matriz_Diagnostico.csv (no contienen secretos).' -ForegroundColor Green
