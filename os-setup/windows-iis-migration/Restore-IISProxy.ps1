<#
==============================================================================
 os-setup/windows-iis-migration/Restore-IISProxy.ps1
 TO-BE (Windows Server 2019 / IIS 10) 에 AS-IS(2012 / IIS 8) 백업 적용
==============================================================================
 실행 단계 (기존 IP 를 그대로 쓰므로 IP 전환 전/후로 나눈다)

   1) Prepare  : 2012 가 아직 서비스 중일 때, 2019 를 임시 IP 로 띄운 상태에서 실행
                 - IIS 기능/ARR/URL Rewrite 설치 확인
                 - 인증서, 콘텐츠, 앱 풀, 사이트, ARR 서버팜/프록시/Rewrite 규칙 적용
                 - SSL 바인딩, hosts, 방화벽
                 - 사이트는 "중지" 상태로 둔다 (IP 가 아직 없으므로)
   2) Cutover  : 2012 를 내리고 2019 에 기존 IP 를 넣은 직후 실행
                 - 고정 경로(route -p) 복원, 앱 풀/사이트 기동, Verify 자동 실행
   3) Verify   : 언제든 다시 실행 가능 (읽기 전용)
                 - 백업 요약과 개수 비교, 바인딩 응답, 내부 서버(백엔드) 연결 확인

 사용 예 (관리자 PowerShell, Windows PowerShell 5.1)
   .\Restore-IISProxy.ps1 -BackupDir D:\HOST_20261211_190000 -Phase Prepare -InstallerDir D:\iis_ext
   .\Restore-IISProxy.ps1 -BackupDir D:\HOST_20261211_190000 -Phase Cutover
   .\Restore-IISProxy.ps1 -BackupDir D:\HOST_20261211_190000 -Phase Verify

 옵션
   -InstallerDir      URL Rewrite / ARR MSI 가 있는 폴더 (폐쇄망 설치용)
                      rewrite_amd64*.msi, *ExternalDiskCache*.msi(또는 *cache*.msi), requestRouter_amd64*.msi
   -ImportConfigKeys  AS-IS IIS 설정 암호화 키 가져오기 (앱 풀을 사용자 계정으로 돌리는 경우 필요)
   -ApplySchannel     AS-IS SCHANNEL(TLS 프로토콜/암호) 레지스트리를 그대로 적용 (기본: 비교만)
   -SkipContent       사이트 콘텐츠 복원 생략

 되돌리기 : Prepare 시작 시 IIS 백업을 만든다.
            appcmd restore backup "before_restore_<일시>"  (이름은 로그에 표시)
==============================================================================
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$BackupDir,
    [Parameter(Mandatory = $true)][ValidateSet('Prepare', 'Cutover', 'Verify')][string]$Phase,
    [string]$InstallerDir,
    [switch]$ImportConfigKeys,
    [switch]$ApplySchannel,
    [switch]$SkipContent
)

$ErrorActionPreference = 'Stop'
$ts     = Get-Date -Format 'yyyyMMdd_HHmmss'
$appcmd = Join-Path $env:windir 'System32\inetsrv\appcmd.exe'
$ahPath = Join-Path $env:windir 'System32\inetsrv\config\applicationHost.config'
$script:Pass = 0; $script:Fail = 0; $script:Warn = 0

function Write-Log([string]$msg, [string]$level = 'INFO') {
    $line = '[{0}] {1} - {2}' -f $level, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    switch ($level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'FAIL'  { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        'PASS'  { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line }
    }
    Add-Content -Path (Join-Path $BackupDir "restore_$Phase.log") -Value $line -Encoding UTF8
}
function Check([string]$msg, [bool]$ok) {
    if ($ok) { $script:Pass++; Write-Log "[PASS] $msg" 'PASS' } else { $script:Fail++; Write-Log "[FAIL] $msg" 'FAIL' }
}
function Warn([string]$msg) { $script:Warn++; Write-Log "[WARN] $msg" 'WARN' }
# appcmd 실행: 인자를 배열로 넘겨 이름에 공백이 있어도 안전하게 (cmd /c 를 쓰지 않음)
function Invoke-Appcmd([string[]]$cmdArgs) {
    $ErrorActionPreference = 'Continue'   # appcmd 오류 출력 때문에 스크립트가 멈추지 않도록 (결과는 Code 로 판단)
    $out = & $appcmd @cmdArgs 2>&1
    return @{ Code = $LASTEXITCODE; Out = ($out -join "`n") }
}

# ------------------------------------------------------------------------------
# 공통 사전 점검
# ------------------------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host '[ERROR] 관리자 권한 PowerShell 에서 실행하세요.' -ForegroundColor Red; exit 1 }
$BackupDir = (Resolve-Path $BackupDir).Path
foreach ($need in 'summary.json', 'iis\inetsrv_config\applicationHost.config', 'iis\sites.xml', 'iis\apppools.xml', 'iis\bindings.csv') {
    if (-not (Test-Path (Join-Path $BackupDir $need))) { Write-Host "[ERROR] 백업 폴더에 $need 가 없습니다: $BackupDir" -ForegroundColor Red; exit 1 }
}
$summary  = Get-Content (Join-Path $BackupDir 'summary.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$bindings = Import-Csv (Join-Path $BackupDir 'iis\bindings.csv') -Encoding UTF8
$os = Get-CimInstance Win32_OperatingSystem
Write-Log "=== $Phase 시작: $env:COMPUTERNAME ($($os.Caption)) / 백업: $($summary.Host) $($summary.BackupTime) ==="
if ($os.Caption -notmatch '2019') { Write-Log "이 스크립트는 Windows Server 2019 기준입니다. 현재: $($os.Caption)" 'WARN' }

# 바인딩 문자열 "IP:포트:호스트" 분해
function Split-Binding([string]$bi) {
    $parts = $bi.Split(':')
    $hostHeader = ''
    if ($parts.Count -ge 3) { $hostHeader = ($parts[2..($parts.Count - 1)] -join ':') }
    return @{ IP = $parts[0]; Port = [int]$parts[1]; Host = $hostHeader }
}

# ==============================================================================
# Verify (읽기 전용)
# ==============================================================================
function Invoke-Verify([switch]$CountsOnly) {
    Import-Module WebAdministration
    Write-Log '--- 개수 비교 (백업 요약 기준) ---'
    $sites = @(Get-ChildItem IIS:\Sites)
    foreach ($n in $summary.Sites) {
        $s = $sites | Where-Object { $_.Name -eq $n }
        Check "사이트 존재: $n" ([bool]$s)
        if ($s -and -not $CountsOnly) { Check "사이트 기동: $n ($($s.State))" ($s.State -eq 'Started') }
    }
    foreach ($n in $summary.AppPools) {
        $p = Get-Item "IIS:\AppPools\$n" -ErrorAction SilentlyContinue
        Check "앱 풀 존재: $n" ([bool]$p)
        if ($p -and -not $CountsOnly) { Check "앱 풀 기동: $n ($($p.State))" ($p.State -eq 'Started') }
    }
    [xml]$ah = Get-Content $ahPath
    $farms  = @($ah.SelectNodes('/configuration/webFarms/webFarm')).Count
    $grules = @($ah.SelectNodes('/configuration/system.webServer/rewrite/globalRules/rule')).Count
    $orules = @($ah.SelectNodes('/configuration/system.webServer/rewrite/outboundRules/rule')).Count
    Check "ARR 서버 팜 수 $farms (AS-IS $($summary.WebFarms))" ($farms -eq [int]$summary.WebFarms)
    Check "전역 Rewrite 인바운드 규칙 수 $grules (AS-IS $($summary.GlobalRules))" ($grules -eq [int]$summary.GlobalRules)
    Check "전역 Rewrite 아웃바운드 규칙 수 $orules (AS-IS $($summary.OutboundRules))" ($orules -eq [int]$summary.OutboundRules)
    $proxyNow = $ah.configuration.'system.webServer'.proxy.enabled
    Check "ARR 프록시 사용 여부 '$proxyNow' (AS-IS '$($summary.ProxyEnabled)')" ("$proxyNow" -eq "$($summary.ProxyEnabled)")

    if ($CountsOnly) {
        foreach ($b in $bindings) {
            $live = Get-WebBinding -Name $b.Site | Where-Object { $_.protocol -eq $b.Protocol -and $_.bindingInformation -eq $b.BindingInformation }
            Check "바인딩 존재: $($b.Site) $($b.Protocol) $($b.BindingInformation)" ([bool]$live)
        }
        Write-Log "=== Prepare 점검: PASS $($script:Pass) / FAIL $($script:Fail) / WARN $($script:Warn) (사이트 기동·응답·백엔드 연결은 Cutover 에서 확인) ==="
        return
    }
    Write-Log '--- 바인딩 / 인증서 / 응답 ---'
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor [System.Net.SecurityProtocolType]::Tls11 -bor [System.Net.SecurityProtocolType]::Tls
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    $localIPs = @(Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object { $_.IPAddress })
    foreach ($b in $bindings | Where-Object { $_.Protocol -in 'http', 'https' }) {
        $bi = Split-Binding $b.BindingInformation
        $live = Get-WebBinding -Name $b.Site | Where-Object { $_.protocol -eq $b.Protocol -and $_.bindingInformation -eq $b.BindingInformation }
        Check "바인딩 존재: $($b.Site) $($b.Protocol) $($b.BindingInformation)" ([bool]$live)
        if ($b.Protocol -eq 'https' -and $live) {
            Check "SSL 인증서 연결: $($b.Site) $($b.BindingInformation)" (-not [string]::IsNullOrEmpty($live.certificateHash))
        }
        if ($bi.IP -ne '*' -and $localIPs -notcontains $bi.IP) { Warn "바인딩 IP $($bi.IP) 가 이 서버에 아직 없습니다 (Cutover 전이면 정상)"; continue }
        $target = '127.0.0.1'; if ($bi.IP -ne '*') { $target = $bi.IP }
        $url = '{0}://{1}:{2}/' -f $b.Protocol, $target, $bi.Port
        try {
            $req = [System.Net.HttpWebRequest]::Create($url)
            if ($bi.Host) { $req.Host = $bi.Host }
            $req.Timeout = 10000; $req.AllowAutoRedirect = $false
            $resp = $req.GetResponse(); $code = [int]$resp.StatusCode; $resp.Close()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } else { $code = 0 }
        }
        $hostTxt = '*'; if ($bi.Host) { $hostTxt = $bi.Host }
        Check "응답 $url (Host: $hostTxt) -> HTTP $code" ($code -gt 0 -and $code -lt 500)
    }

    Write-Log '--- 내부 서버(백엔드) 연결 ---'
    $targets = @{}
    foreach ($farm in $ah.SelectNodes('/configuration/webFarms/webFarm')) {
        foreach ($srv in $farm.SelectNodes('server')) {
            $arr = $srv.SelectSingleNode('applicationRequestRouting')
            $httpPort = 80; if ($arr -and $arr.httpPort) { $httpPort = [int]$arr.httpPort }
            $targets["$($srv.address):$httpPort"] = "서버팜 $($farm.name)"
            if ($arr -and $arr.httpsPort) { $targets["$($srv.address):$($arr.httpsPort)"] = "서버팜 $($farm.name)" }
        }
    }
    $ruleNodes = @($ah.SelectNodes('//rewrite//rule/action[@url]'))
    foreach ($a in $ruleNodes) {
        if ($a.url -match '^(https?)://([^/:{}]+)(:(\d+))?') {
            $port = $Matches[4]; if (-not $port) { if ($Matches[1] -eq 'https') { $port = 443 } else { $port = 80 } }
            $targets["$($Matches[2]):$port"] = "Rewrite 규칙 $($a.ParentNode.name)"
        }
    }
    foreach ($k in $targets.Keys | Sort-Object) {
        $hp = $k.Split(':')
        $farmNames = @($ah.SelectNodes('/configuration/webFarms/webFarm') | ForEach-Object { $_.name })
        if ($farmNames -contains $hp[0]) { continue }   # http://<서버팜명>/ 은 위에서 서버별로 확인
        $ok = Test-NetConnection -ComputerName $hp[0] -Port ([int]$hp[1]) -InformationLevel Quiet -WarningAction SilentlyContinue
        Check "백엔드 연결 $k ($($targets[$k]))" $ok
    }

    Write-Log "=== 검증 결과: PASS $($script:Pass) / FAIL $($script:Fail) / WARN $($script:Warn) ==="
}

# ==============================================================================
# Prepare
# ==============================================================================
if ($Phase -eq 'Prepare') {

    # --- 1. IIS 기능 설치 (AS-IS 에 설치돼 있던 Web-* 기능 그대로) ---------------
    $wanted = @(Get-Content (Join-Path $BackupDir 'os\features.txt') -Encoding UTF8 | Where-Object { $_ -like 'Web-*' })
    $wanted += 'Web-Server', 'Web-Mgmt-Console', 'Web-Scripting-Tools'
    $available = @(Get-WindowsFeature | ForEach-Object { $_.Name })
    $toInstall = @($wanted | Sort-Object -Unique | Where-Object { $available -contains $_ -and -not (Get-WindowsFeature $_).Installed })
    $unknown   = @($wanted | Sort-Object -Unique | Where-Object { $available -notcontains $_ })
    if ($unknown.Count) { Write-Log "2019 에 없는 기능(건너뜀): $($unknown -join ', ')" 'WARN' }
    if ($toInstall.Count) {
        Write-Log "IIS 기능 설치: $($toInstall -join ', ')"
        $r = Install-WindowsFeature -Name $toInstall
        if (-not $r.Success) { Write-Log 'IIS 기능 설치 실패' 'ERROR'; exit 1 }
        if ($r.RestartNeeded -eq 'Yes') { Write-Log '기능 설치 후 재부팅이 필요합니다. 재부팅 후 Prepare 를 다시 실행하세요.' 'WARN'; exit 2 }
    } else { Write-Log 'IIS 기능: 추가 설치 없음' }
    Import-Module WebAdministration

    # --- 2. URL Rewrite / ARR ---------------------------------------------------
    function Test-Rewrite { [bool](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\IIS Extensions\URL Rewrite' -ErrorAction SilentlyContinue) }
    function Test-Arr     { [bool](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\IIS Extensions\Application Request Routing' -ErrorAction SilentlyContinue) }
    if ($InstallerDir -and (-not (Test-Rewrite) -or ($summary.ArrInstalled -and -not (Test-Arr)))) {
        foreach ($pattern in 'rewrite*.msi', '*cache*.msi', 'requestRouter*.msi') {
            foreach ($msi in Get-ChildItem $InstallerDir -Filter $pattern -ErrorAction SilentlyContinue) {
                Write-Log "MSI 설치: $($msi.Name)"
                $p = Start-Process msiexec.exe -ArgumentList "/i `"$($msi.FullName)`" /qn /norestart /l*v `"$BackupDir\msi_$($msi.BaseName).log`"" -Wait -PassThru
                if ($p.ExitCode -notin 0, 3010) { Write-Log "MSI 설치 실패 ($($p.ExitCode)): $($msi.Name)" 'ERROR'; exit 1 }
            }
        }
    }
    if ($summary.RewriteInstalled -and -not (Test-Rewrite)) { Write-Log 'URL Rewrite 2.1 이 없습니다. -InstallerDir 로 MSI 를 지정하세요.' 'ERROR'; exit 1 }
    if ($summary.ArrInstalled -and -not (Test-Arr)) { Write-Log 'ARR 3.0 이 없습니다. -InstallerDir 로 MSI 를 지정하세요.' 'ERROR'; exit 1 }
    Write-Log "URL Rewrite: $(Test-Rewrite) / ARR: $(Test-Arr)" 'OK'

    # --- 3. 적용 전 IIS 백업 (되돌리기용) ----------------------------------------
    $restoreName = "before_restore_$ts"
    $r = Invoke-Appcmd @('add', 'backup', $restoreName)
    Write-Log "IIS 백업 생성: $restoreName  (되돌리기: appcmd restore backup $restoreName)" 'OK'

    # --- 4. IIS 설정 암호화 키 (선택) -------------------------------------------
    if ($ImportConfigKeys) {
        $regiis = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\aspnet_regiis.exe'
        foreach ($k in 'iisConfigurationKey', 'iisWasKey') {
            $f = Join-Path $BackupDir "iis\$k.xml"
            if (Test-Path $f) { & $regiis -pi $k $f | Out-Null; Write-Log "IIS 암호화 키 가져오기: $k" }
            else { Write-Log "키 파일 없음: $f" 'WARN' }
        }
    }

    # --- 5. 인증서 ---------------------------------------------------------------
    $pfxFiles = @(Get-ChildItem (Join-Path $BackupDir 'certs') -Filter '*.pfx' -ErrorAction SilentlyContinue)
    if ($pfxFiles.Count) {
        $pw = Read-Host '백업 때 지정한 PFX 비밀번호' -AsSecureString
        foreach ($f in $pfxFiles) {
            $store = $f.BaseName.Split('_')[0]; $thumb = $f.BaseName.Split('_')[1]
            if (Test-Path "Cert:\LocalMachine\$store\$thumb") { Write-Log "인증서 이미 있음: $store\$thumb"; continue }
            Import-PfxCertificate -FilePath $f.FullName -CertStoreLocation "Cert:\LocalMachine\$store" -Password $pw -Exportable | Out-Null
            Write-Log "인증서 가져오기: $store\$thumb" 'OK'
        }
    }
    foreach ($store in 'CA', 'Root') {
        foreach ($cer in Get-ChildItem (Join-Path $BackupDir "certs\$store") -Filter '*.cer' -ErrorAction SilentlyContinue) {
            if (-not (Test-Path "Cert:\LocalMachine\$store\$($cer.BaseName)")) {
                Import-Certificate -FilePath $cer.FullName -CertStoreLocation "Cert:\LocalMachine\$store" | Out-Null
                Write-Log "CA 인증서 추가: $store\$($cer.BaseName)"
            }
        }
    }

    # --- 6. 콘텐츠 ---------------------------------------------------------------
    if (-not $SkipContent) {
        foreach ($p in Get-Content (Join-Path $BackupDir 'content\paths.txt') -Encoding UTF8) {
            if (-not $p) { continue }
            $src = Join-Path $BackupDir ('content\' + ($p -replace ':', '' -replace '\\', '_'))
            if (-not (Test-Path $src)) { Write-Log "백업에 콘텐츠 없음(건너뜀): $p" 'WARN'; continue }
            New-Item -ItemType Directory -Path $p -Force | Out-Null
            robocopy $src $p /E /COPY:DATS /R:1 /W:1 /NP /NFL /NDL | Out-Null
            if ($LASTEXITCODE -ge 8) { Write-Log "콘텐츠 복원 실패: $p (robocopy $LASTEXITCODE)" 'ERROR' } else { Write-Log "콘텐츠 복원: $p" }
        }
    }

    # --- 7. 앱 풀 / 사이트 (appcmd /in) ----------------------------------------
    function Import-AppcmdObjects([string]$xmlFile, [string]$kind) {
        [xml]$doc = Get-Content $xmlFile -Raw
        $tag = $kind.ToUpper()
        foreach ($node in $doc.SelectNodes("/appcmd/$tag")) {
            $name = $node.GetAttribute("$tag.NAME")
            if ($kind -eq 'site') { $exists = Test-Path "IIS:\Sites\$name" } else { $exists = Test-Path "IIS:\AppPools\$name" }
            if ($kind -eq 'site') {
                # 같은 ID 를 쓰는 다른 이름의 사이트(새 서버의 Default Web Site 등) 정리
                $id = $node.GetAttribute('SITE.ID')
                $clash = Get-ChildItem IIS:\Sites | Where-Object { $_.Id -eq [int]$id -and $_.Name -ne $name }
                foreach ($c in $clash) { Invoke-Appcmd @('delete', 'site', $c.Name) | Out-Null; Write-Log "ID 충돌로 기존 사이트 삭제: $($c.Name) (id $id)" 'WARN' }
            }
            if ($exists) { Invoke-Appcmd @('delete', $kind, $name) | Out-Null; Write-Log "기존 $kind 교체: $name" }
            $tmp = Join-Path $env:TEMP "iis_import_$kind.xml"
            [IO.File]::WriteAllText($tmp, "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`r`n<appcmd>$($node.OuterXml)</appcmd>", (New-Object Text.UTF8Encoding($false)))
            $outF = "$tmp.out"; $errF = "$tmp.err"
            $p = Start-Process -FilePath $appcmd -ArgumentList 'add', $kind, '/in' -RedirectStandardInput $tmp `
                 -RedirectStandardOutput $outF -RedirectStandardError $errF -NoNewWindow -Wait -PassThru
            if ($p.ExitCode -ne 0) {
                Write-Log "$kind 가져오기 실패: $name - $(Get-Content $outF -Raw) $(Get-Content $errF -Raw)" 'ERROR'; exit 1
            }
            Remove-Item $outF, $errF -Force -ErrorAction SilentlyContinue
            Write-Log "$kind 가져오기: $name" 'OK'
            Remove-Item $tmp -Force
        }
    }
    Import-AppcmdObjects (Join-Path $BackupDir 'iis\apppools.xml') 'apppool'
    Import-AppcmdObjects (Join-Path $BackupDir 'iis\sites.xml') 'site'
    foreach ($n in $summary.Sites) { Invoke-Appcmd @('stop', 'site', $n) | Out-Null }
    Write-Log '사이트는 Cutover 까지 중지 상태로 둡니다.'

    # --- 8. 서버 수준 섹션 병합 (ARR 서버팜, 프록시, Rewrite, IP 제한, 사이트 기본값, 사이트별 location)
    [xml]$old = Get-Content (Join-Path $BackupDir 'iis\inetsrv_config\applicationHost.config') -Raw
    $new = New-Object System.Xml.XmlDocument; $new.PreserveWhitespace = $true; $new.Load($ahPath)
    function Get-OrCreate([System.Xml.XmlNode]$root, [string]$relPath) {
        $cur = $root
        foreach ($seg in $relPath.Split('/')) {
            $next = $cur.SelectSingleNode($seg)
            if (-not $next) { $next = $cur.OwnerDocument.CreateElement($seg); [void]$cur.AppendChild($next) }
            $cur = $next
        }
        return $cur
    }
    function Merge-Section([string]$relPath) {
        $src = $old.SelectSingleNode("/configuration/$relPath")
        if (-not $src) { return }
        $parentPath = ($relPath -split '/' | Select-Object -SkipLast 1) -join '/'
        $parent = $new.DocumentElement; if ($parentPath) { $parent = Get-OrCreate $new.DocumentElement $parentPath }
        $dst = $new.SelectSingleNode("/configuration/$relPath")
        $imp = $new.ImportNode($src, $true)
        if ($dst) { [void]$parent.ReplaceChild($imp, $dst) } else { [void]$parent.AppendChild($imp) }
        Write-Log "섹션 적용: $relPath"
    }
    foreach ($sec in 'webFarms', 'system.webServer/proxy', 'system.webServer/rewrite',
                     'system.webServer/security/ipSecurity', 'system.webServer/security/dynamicIpSecurity',
                     'system.webServer/httpErrors', 'system.applicationHost/sites/siteDefaults') {
        Merge-Section $sec
    }
    # 사이트별 설정(<location path="사이트명...">): 인증, IP 제한, 사이트 수준 rewrite 등
    foreach ($loc in $old.SelectNodes('/configuration/location[@path]')) {
        $first = $loc.GetAttribute('path').Split('/')[0]
        if ($summary.Sites -notcontains $first) { continue }
        $existing = $new.SelectSingleNode("/configuration/location[@path=`"$($loc.GetAttribute('path'))`"]")
        $imp = $new.ImportNode($loc, $true)
        if ($existing) { [void]$new.DocumentElement.ReplaceChild($imp, $existing) } else { [void]$new.DocumentElement.AppendChild($imp) }
        Write-Log "사이트 location 적용: $($loc.GetAttribute('path'))"
    }
    $ws = New-Object System.Xml.XmlWriterSettings; $ws.Encoding = New-Object Text.UTF8Encoding($false); $ws.Indent = $false
    $w = [System.Xml.XmlWriter]::Create($ahPath, $ws); $new.Save($w); $w.Close()
    $chk = Invoke-Appcmd @('list', 'config', '-section:webFarms')
    if ($chk.Code -ne 0) {
        Write-Log "applicationHost.config 검사 실패 - 되돌립니다: $($chk.Out)" 'ERROR'
        Invoke-Appcmd @('restore', 'backup', $restoreName) | Out-Null; exit 1
    }
    Write-Log 'ARR 서버팜 / 프록시 / Rewrite / 사이트별 설정 적용 완료' 'OK'

    # 2012 에서 등록한 타사 모듈이 2019 에 없는지 확인
    $newMods = @($new.SelectNodes('/configuration/system.webServer/globalModules/add') | ForEach-Object { $_.name })
    foreach ($m in $old.SelectNodes('/configuration/system.webServer/globalModules/add')) {
        if ($newMods -notcontains $m.name) { Write-Log "AS-IS 에만 있는 IIS 모듈: $($m.name) ($($m.image)) - 별도 설치 검토" 'WARN' }
    }

    # --- 9. SSL 인증서 바인딩 ----------------------------------------------------
    foreach ($b in $bindings | Where-Object { $_.Protocol -eq 'https' -and $_.CertificateHash }) {
        $live = Get-WebBinding -Name $b.Site | Where-Object { $_.protocol -eq 'https' -and $_.bindingInformation -eq $b.BindingInformation }
        if (-not $live) { Write-Log "https 바인딩 없음: $($b.Site) $($b.BindingInformation)" 'ERROR'; continue }
        $store = $b.CertificateStoreName; if (-not $store) { $store = 'My' }
        try { $live.RemoveSslCertificate() } catch { }
        try {
            $live.AddSslCertificate($b.CertificateHash, $store)
            Write-Log "SSL 바인딩: $($b.Site) $($b.BindingInformation) -> $($b.CertificateHash)" 'OK'
        } catch { Write-Log "SSL 바인딩 실패: $($b.Site) $($b.BindingInformation) - $($_.Exception.Message)" 'ERROR' }
    }

    # --- 10. hosts ---------------------------------------------------------------
    $hostsNow = Join-Path $env:windir 'System32\drivers\etc\hosts'
    Copy-Item $hostsNow "$hostsNow.before_restore_$ts" -Force
    Copy-Item (Join-Path $BackupDir 'os\hosts') $hostsNow -Force
    Write-Log "hosts 복원 (기존 파일: hosts.before_restore_$ts)" 'OK'

    # --- 11. 방화벽: 80/443 외 바인딩 포트 ---------------------------------------
    $ports = @($bindings | Where-Object { $_.Protocol -in 'http', 'https' } | ForEach-Object { (Split-Binding $_.BindingInformation).Port } | Sort-Object -Unique)
    foreach ($port in $ports | Where-Object { $_ -notin 80, 443 }) {
        $name = "IIS-Migrated-TCP-$port"
        if (-not (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -DisplayName $name -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow | Out-Null
            Write-Log "방화벽 인바운드 허용: TCP $port"
        }
    }

    # --- 12. SCHANNEL (TLS) ------------------------------------------------------
    $sch = Join-Path $BackupDir 'os\schannel.reg'
    if (Test-Path $sch) {
        $proto = Select-String -Path $sch -Pattern 'Protocols\\([^\\\]]+)\\(Server|Client)\]' | ForEach-Object { $_.Matches[0].Groups[1].Value + '/' + $_.Matches[0].Groups[2].Value } | Sort-Object -Unique
        if ($proto) { Write-Log "AS-IS 에서 명시 설정한 TLS 프로토콜: $($proto -join ', ')" }
        if ($ApplySchannel) { reg import $sch 2>&1 | Out-Null; Write-Log 'SCHANNEL 레지스트리 적용 - 재부팅 후 반영' 'WARN' }
        else { Write-Log 'SCHANNEL 은 적용하지 않았습니다(2019 기본값). TLS 1.0/1.1 이 필요한 클라이언트가 있으면 -ApplySchannel 검토' }
    }

    Write-Log '=== Prepare 완료 ===' 'OK'
    Write-Log '다음: 2012 서비스 중지/NIC 비활성 -> 2019 에 기존 IP 설정 -> -Phase Cutover 실행'
    Invoke-Verify -CountsOnly
    exit 0
}

# ==============================================================================
# Cutover (2019 에 기존 IP 를 넣은 뒤)
# ==============================================================================
if ($Phase -eq 'Cutover') {
    Import-Module WebAdministration
    $localIPs = @(Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object { $_.IPAddress })
    $needIPs = @($bindings | ForEach-Object { (Split-Binding $_.BindingInformation).IP } | Where-Object { $_ -and $_ -ne '*' } | Sort-Object -Unique)
    foreach ($ip in $needIPs) {
        if ($localIPs -notcontains $ip) { Write-Log "바인딩 IP $ip 가 아직 이 서버에 없습니다. IP 설정 후 다시 실행하세요." 'ERROR'; exit 1 }
    }

    # 고정 경로 복원 (PersistentRoutes: "대상,마스크,게이트웨이,메트릭")
    $rf = Join-Path $BackupDir 'os\persistent_routes.reg'
    if (Test-Path $rf) {
        foreach ($line in Get-Content $rf -Encoding Unicode) {
            if ($line -match '^"([\d\.]+),([\d\.]+),([\d\.]+),(\d+)"=') {
                $out = cmd /c "route -p add $($Matches[1]) mask $($Matches[2]) $($Matches[3]) metric $($Matches[4]) 2>&1"
                Write-Log "고정 경로: $($Matches[1])/$($Matches[2]) via $($Matches[3]) - $($out -join ' ')"
            }
        }
    }

    iisreset /restart | Out-Null
    foreach ($n in $summary.AppPools) { try { Start-WebAppPool -Name $n -ErrorAction Stop } catch { } }
    foreach ($n in $summary.Sites) {
        try { Start-Website -Name $n -ErrorAction Stop; Write-Log "사이트 기동: $n" 'OK' }
        catch { Write-Log "사이트 기동 실패: $n - $($_.Exception.Message)" 'ERROR' }
    }
    Write-Log '앞단 장비(L4/방화벽/게이트웨이)의 ARP 캐시가 2012 MAC 을 기억하면 몇 분간 접속이 안 될 수 있습니다. 필요 시 장비 담당자에게 ARP 갱신 요청.' 'WARN'
    Invoke-Verify
    exit 0
}

if ($Phase -eq 'Verify') { Invoke-Verify; if ($script:Fail -gt 0) { exit 1 } else { exit 0 } }
