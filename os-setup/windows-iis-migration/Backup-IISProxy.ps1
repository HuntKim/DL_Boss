<#
==============================================================================
 os-setup/windows-iis-migration/Backup-IISProxy.ps1
 AS-IS (Windows Server 2012 / IIS 8) 리버스 프록시 서버 백업
==============================================================================
 용도  : 외부 접속을 내부 서버로 전달하는 IIS(ARR + URL Rewrite) 서버를
         Windows Server 2019 / IIS 10 신규 VM 으로 이전하기 위한 백업
 실행  : 관리자 PowerShell (PowerShell 4.0 이상, 2012 기본 버전으로 동작)
         .\Backup-IISProxy.ps1                      # 기본: C:\migration_backup\<호스트명>_<일시>
         .\Backup-IISProxy.ps1 -OutRoot D:\backup   # 저장 위치 지정
         .\Backup-IISProxy.ps1 -SkipContent         # 사이트 폴더(콘텐츠) 복사 생략
 결과  : 백업 폴더 + 같은 이름의 .zip
         Restore-IISProxy.ps1 이 이 폴더를 그대로 읽어 2019 에 적용한다.

 이 스크립트는 AS-IS 서버의 설정을 읽기만 한다 (변경 없음).
 단, "appcmd add backup" 으로 IIS 자체 백업본 1개를 만든다
 (C:\Windows\System32\inetsrv\backup\pre_migration_<일시>).

 보안 주의 : 결과물에는 인증서 개인 키(PFX)와 IIS 설정 암호화 키가 들어간다.
             USB/공유폴더에 그대로 두지 말고, 이전이 끝나면 삭제할 것.
==============================================================================
#>
[CmdletBinding()]
param(
    [string]$OutRoot = 'C:\migration_backup',
    [switch]$SkipContent,
    [switch]$SkipConfigKeys
)

$ErrorActionPreference = 'Stop'
$ts      = Get-Date -Format 'yyyyMMdd_HHmmss'
$hostN   = $env:COMPUTERNAME
$dir     = Join-Path $OutRoot "${hostN}_${ts}"
$appcmd  = Join-Path $env:windir 'System32\inetsrv\appcmd.exe'

function Write-Log([string]$msg, [string]$level = 'INFO') {
    $line = '[{0}] {1} - {2}' -f $level, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    switch ($level) { 'ERROR' { Write-Host $line -ForegroundColor Red } 'WARN' { Write-Host $line -ForegroundColor Yellow }
                      'OK' { Write-Host $line -ForegroundColor Green } default { Write-Host $line } }
    Add-Content -Path (Join-Path $dir 'backup.log') -Value $line -Encoding UTF8
}
function Save-Text([string]$name, $content) {
    $content | Out-File -FilePath (Join-Path $dir $name) -Encoding UTF8 -Width 4096
}

# ------------------------------------------------------------------------------
# 0. 사전 점검
# ------------------------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host '[ERROR] 관리자 권한 PowerShell 에서 실행하세요.' -ForegroundColor Red; exit 1 }
if (-not (Test-Path $appcmd)) { Write-Host "[ERROR] IIS 가 설치되어 있지 않습니다: $appcmd" -ForegroundColor Red; exit 1 }

New-Item -ItemType Directory -Path $dir -Force | Out-Null
foreach ($sub in 'iis','certs','os','content','reference') { New-Item -ItemType Directory -Path (Join-Path $dir $sub) -Force | Out-Null }
Import-Module WebAdministration
Write-Log "백업 시작: $hostN -> $dir"

$os = Get-WmiObject Win32_OperatingSystem
$iisVer = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\InetStp').VersionString
Write-Log "OS: $($os.Caption) / IIS: $iisVer"

# ------------------------------------------------------------------------------
# 1. IIS 설정 전체
# ------------------------------------------------------------------------------
& $appcmd add backup "pre_migration_$ts" | Out-Null
Write-Log "IIS 자체 백업 생성: inetsrv\backup\pre_migration_$ts"

Copy-Item (Join-Path $env:windir 'System32\inetsrv\config') (Join-Path $dir 'iis\inetsrv_config') -Recurse -Force
Write-Log 'inetsrv\config 복사 (applicationHost.config, administration.config, redirection.config 등)'

# appcmd XML: 2019 에서 "appcmd add ... /in" 으로 그대로 가져올 수 있는 형식
# appcmd 출력을 바이트 그대로 파일에 저장 (cmd /c 따옴표 처리 문제를 피하려고 Start-Process 사용)
function Export-AppcmdXml([string]$kind, [string]$file) {
    $err = "$file.err"
    $p = Start-Process -FilePath $appcmd -ArgumentList 'list', $kind, '/config', '/xml' `
         -RedirectStandardOutput $file -RedirectStandardError $err -NoNewWindow -Wait -PassThru
    if ($p.ExitCode -ne 0 -or -not (Test-Path $file) -or (Get-Item $file).Length -eq 0) {
        Write-Log "appcmd list $kind 실패 (exit $($p.ExitCode)): $(Get-Content $err -Raw)" 'ERROR'; exit 1
    }
    Remove-Item $err -Force -ErrorAction SilentlyContinue
}
Export-AppcmdXml 'apppool' (Join-Path $dir 'iis\apppools.xml')
Export-AppcmdXml 'site'    (Join-Path $dir 'iis\sites.xml')
Write-Log 'appcmd 내보내기: apppools.xml, sites.xml'

# 참고용: 주요 섹션을 사람이 읽기 쉬운 형태로
$sections = @(
    'webFarms',
    'system.webServer/proxy',
    'system.webServer/rewrite/globalRules',
    'system.webServer/rewrite/outboundRules',
    'system.webServer/rewrite/rewriteMaps',
    'system.webServer/rewrite/allowedServerVariables',
    'system.webServer/security/ipSecurity',
    'system.webServer/security/requestFiltering',
    'system.webServer/globalModules',
    'system.applicationHost/sites/siteDefaults'
)
foreach ($s in $sections) {
    $safe = ($s -replace '[/\.]', '_')
    $ErrorActionPreference = 'Continue'   # 섹션이 없으면 appcmd 가 오류를 내므로 중단하지 않음
    $out = & $appcmd list config "-section:$s" 2>&1
    $ErrorActionPreference = 'Stop'
    Save-Text "reference\section_$safe.txt" $out
}
Write-Log '주요 섹션 참고본 저장 (reference\section_*.txt)'

# ------------------------------------------------------------------------------
# 2. 바인딩 + 인증서
# ------------------------------------------------------------------------------
$bindings = foreach ($site in Get-ChildItem IIS:\Sites) {
    foreach ($b in $site.Bindings.Collection) {
        New-Object PSObject -Property ([ordered]@{
            Site                 = $site.Name
            Protocol             = $b.protocol
            BindingInformation   = $b.bindingInformation
            SslFlags             = $b.sslFlags
            CertificateHash      = $b.certificateHash
            CertificateStoreName = $b.certificateStoreName
        })
    }
}
$bindings | Export-Csv (Join-Path $dir 'iis\bindings.csv') -NoTypeInformation -Encoding UTF8
Write-Log ("바인딩 {0}개 저장 (bindings.csv)" -f @($bindings).Count)

cmd /c 'netsh http show sslcert' | Out-File (Join-Path $dir 'reference\netsh_sslcert.txt') -Encoding UTF8

# 바인딩에 쓰인 인증서 + 로컬 컴퓨터 개인 저장소의 개인 키 보유 인증서를 PFX 로 내보낸다
$usedHashes = @($bindings | Where-Object { $_.CertificateHash } | ForEach-Object { $_.CertificateHash.ToUpper() })
$certList = @()
foreach ($store in 'My','WebHosting') {
    $path = "Cert:\LocalMachine\$store"
    if (-not (Test-Path $path)) { continue }
    foreach ($c in Get-ChildItem $path) {
        $certList += New-Object PSObject -Property ([ordered]@{
            Store = $store; Thumbprint = $c.Thumbprint; Subject = $c.Subject; NotAfter = $c.NotAfter
            HasPrivateKey = $c.HasPrivateKey; UsedByBinding = ($usedHashes -contains $c.Thumbprint.ToUpper())
        })
    }
}
$certList | Export-Csv (Join-Path $dir 'certs\cert_list.csv') -NoTypeInformation -Encoding UTF8

$pfxPw = Read-Host '인증서 PFX 보호용 비밀번호 입력 (복원 시 동일하게 입력)' -AsSecureString
$exportFail = 0
foreach ($c in $certList | Where-Object { $_.HasPrivateKey }) {
    $file = Join-Path $dir ("certs\{0}_{1}.pfx" -f $c.Store, $c.Thumbprint)
    try {
        Get-Item "Cert:\LocalMachine\$($c.Store)\$($c.Thumbprint)" |
            Export-PfxCertificate -FilePath $file -Password $pfxPw -ChainOption BuildChain | Out-Null
        Write-Log ("인증서 내보내기: {0} (만료 {1:yyyy-MM-dd})" -f $c.Subject, $c.NotAfter) 'OK'
    } catch {
        $exportFail++
        $lvl = 'WARN'; if ($c.UsedByBinding) { $lvl = 'ERROR' }
        Write-Log ("인증서 내보내기 실패(개인 키 내보내기 불가 설정일 수 있음): {0} - {1}" -f $c.Subject, $_.Exception.Message) $lvl
    }
    if ($c.NotAfter -lt (Get-Date).AddDays(60)) { Write-Log ("인증서 만료 임박: {0} ({1:yyyy-MM-dd})" -f $c.Subject, $c.NotAfter) 'WARN' }
}
# 중간/루트 CA (체인 누락 대비)
foreach ($store in 'CA','Root') {
    $cas = Get-ChildItem "Cert:\LocalMachine\$store" | Where-Object { $_.NotAfter -gt (Get-Date) }
    $sub = Join-Path $dir "certs\$store"; New-Item -ItemType Directory $sub -Force | Out-Null
    foreach ($ca in $cas) { Export-Certificate -Cert $ca -FilePath (Join-Path $sub "$($ca.Thumbprint).cer") | Out-Null }
}
Write-Log '중간/루트 CA 인증서 저장 (certs\CA, certs\Root)'

# ------------------------------------------------------------------------------
# 3. IIS 설정 암호화 키 (앱 풀 사용자 계정 비밀번호 등 암호화 값 복원용)
# ------------------------------------------------------------------------------
if (-not $SkipConfigKeys) {
    $regiis = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\aspnet_regiis.exe'
    if (Test-Path $regiis) {
        foreach ($k in 'iisConfigurationKey','iisWasKey') {
            $out = & $regiis -px $k (Join-Path $dir "iis\$k.xml") -pri 2>&1
            Write-Log "IIS 암호화 키 내보내기: $k"
        }
    } else { Write-Log 'aspnet_regiis(v4) 없음 - 암호화 키 내보내기 생략' 'WARN' }
}

# ------------------------------------------------------------------------------
# 4. 내부 서버로 가는 경로 정보 (프록시 서버 누락 1순위)
# ------------------------------------------------------------------------------
Copy-Item (Join-Path $env:windir 'System32\drivers\etc\hosts') (Join-Path $dir 'os\hosts') -Force
reg export 'HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\PersistentRoutes' (Join-Path $dir 'os\persistent_routes.reg') /y 2>&1 | Out-Null
Save-Text 'reference\route_print.txt' (cmd /c 'route print')
Save-Text 'reference\ipconfig_all.txt' (cmd /c 'ipconfig /all')
Save-Text 'reference\winhttp_proxy.txt' (cmd /c 'netsh winhttp show proxy')
Write-Log 'hosts, 고정 경로(PersistentRoutes), ipconfig, winhttp 프록시 저장'

# ------------------------------------------------------------------------------
# 5. 보안/OS 설정
# ------------------------------------------------------------------------------
reg export 'HKLM\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL' (Join-Path $dir 'os\schannel.reg') /y 2>&1 | Out-Null
reg export 'HKLM\SOFTWARE\Microsoft\.NETFramework\v4.0.30319' (Join-Path $dir 'reference\dotnet4_x64.reg') /y 2>&1 | Out-Null
cmd /c "netsh advfirewall export `"$(Join-Path $dir 'reference\firewall.wfw')`"" | Out-Null
Get-WindowsFeature | Where-Object { $_.Installed } | Select-Object -ExpandProperty Name |
    Out-File (Join-Path $dir 'os\features.txt') -Encoding UTF8
Get-ItemProperty 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName } | Select-Object DisplayName, DisplayVersion, Publisher | Sort-Object DisplayName |
    Export-Csv (Join-Path $dir 'reference\programs.csv') -NoTypeInformation -Encoding UTF8
Get-ScheduledTask | Where-Object { $_.TaskPath -notlike '\Microsoft\*' } | ForEach-Object {
    Export-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath |
        Out-File (Join-Path $dir ("reference\task_{0}.xml" -f ($_.TaskName -replace '[\\/:*?"<>|]', '_'))) -Encoding UTF8
}
foreach ($f in 'Framework64\v4.0.30319\Config\web.config','Framework64\v4.0.30319\Config\machine.config') {
    $p = Join-Path $env:windir "Microsoft.NET\$f"
    if (Test-Path $p) { Copy-Item $p (Join-Path $dir ("reference\" + ($f -replace '\\', '_'))) }
}
Write-Log 'SCHANNEL, 방화벽, 설치 기능/프로그램, 예약 작업, .NET config 저장'

# ------------------------------------------------------------------------------
# 6. 사이트 콘텐츠 (물리 경로 + 가상 디렉터리)
# ------------------------------------------------------------------------------
$paths = @()
foreach ($site in Get-ChildItem IIS:\Sites) {
    $paths += [Environment]::ExpandEnvironmentVariables($site.physicalPath)
    foreach ($vd in Get-WebVirtualDirectory -Site $site.Name) { $paths += [Environment]::ExpandEnvironmentVariables($vd.physicalPath) }
    foreach ($app in Get-WebApplication -Site $site.Name) { $paths += [Environment]::ExpandEnvironmentVariables($app.PhysicalPath) }
}
$paths = $paths | Where-Object { $_ } | Sort-Object -Unique
$paths | Out-File (Join-Path $dir 'content\paths.txt') -Encoding UTF8
if (-not $SkipContent) {
    foreach ($p in $paths) {
        if (-not (Test-Path $p)) { Write-Log "콘텐츠 경로 없음: $p" 'WARN'; continue }
        $dest = Join-Path $dir ('content\' + ($p -replace ':', '' -replace '\\', '_'))
        robocopy $p $dest /E /COPY:DATS /R:1 /W:1 /NP /NFL /NDL /XD logs | Out-Null
        if ($LASTEXITCODE -ge 8) { Write-Log "콘텐츠 복사 실패: $p (robocopy $LASTEXITCODE)" 'ERROR' }
        else { Write-Log "콘텐츠 복사: $p" }
    }
} else { Write-Log '콘텐츠 복사 생략 (-SkipContent)' 'WARN' }

# ------------------------------------------------------------------------------
# 7. 요약 (복원 후 검증 비교용)
# ------------------------------------------------------------------------------
[xml]$ah = Get-Content (Join-Path $dir 'iis\inetsrv_config\applicationHost.config')
$sum = [ordered]@{
    Host            = $hostN
    BackupTime      = $ts
    OS              = $os.Caption
    IIS             = $iisVer
    Sites           = @(Get-ChildItem IIS:\Sites | ForEach-Object { $_.Name })
    AppPools        = @(Get-ChildItem IIS:\AppPools | ForEach-Object { $_.Name })
    Bindings        = @($bindings).Count
    WebFarms        = @($ah.SelectNodes('/configuration/webFarms/webFarm')).Count
    WebFarmServers  = @($ah.SelectNodes('/configuration/webFarms/webFarm/server') | ForEach-Object { $_.address })
    GlobalRules     = @($ah.SelectNodes('/configuration/system.webServer/rewrite/globalRules/rule')).Count
    OutboundRules   = @($ah.SelectNodes('/configuration/system.webServer/rewrite/outboundRules/rule')).Count
    ProxyEnabled    = $ah.configuration.'system.webServer'.proxy.enabled
    ArrInstalled    = [bool](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\IIS Extensions\Application Request Routing' -ErrorAction SilentlyContinue)
    RewriteInstalled= [bool](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\IIS Extensions\URL Rewrite' -ErrorAction SilentlyContinue)
    CertExportFail  = $exportFail
}
$sum | ConvertTo-Json -Depth 3 | Out-File (Join-Path $dir 'summary.json') -Encoding UTF8
Write-Log ("요약: 사이트 {0}, 앱풀 {1}, 바인딩 {2}, 서버팜 {3}, 전역 Rewrite 규칙 {4}, 프록시 사용 {5}" -f `
    $sum.Sites.Count, $sum.AppPools.Count, $sum.Bindings, $sum.WebFarms, $sum.GlobalRules, $sum.ProxyEnabled)

# 사이트 web.config 안의 rewrite 규칙도 있는지 알림 (콘텐츠 복사로 함께 이전됨)
foreach ($p in $paths) {
    $wc = Join-Path $p 'web.config'
    if ((Test-Path $wc) -and (Select-String -Path $wc -Pattern '<rewrite' -Quiet)) {
        Write-Log "사이트 web.config 에 Rewrite 규칙 있음: $wc" 'WARN'
    }
}

# ------------------------------------------------------------------------------
# 8. 압축
# ------------------------------------------------------------------------------
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = "$dir.zip"
[System.IO.Compression.ZipFile]::CreateFromDirectory($dir, $zip)
Write-Log "백업 완료: $zip" 'OK'
if ($exportFail -gt 0) { Write-Log "내보내지 못한 인증서 $exportFail 개 - certs\cert_list.csv 확인 후 재발급/원본 PFX 확보 필요" 'WARN' }
Write-Host ''
Write-Host '다음 단계: zip 을 2019 서버로 복사 -> 압축 해제 -> Restore-IISProxy.ps1 -BackupDir <폴더> -Phase Prepare' -ForegroundColor Cyan
