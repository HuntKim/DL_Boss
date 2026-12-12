# IIS 리버스 프록시 이전 작업 이력 (2026-12-12)

Windows 2012 / IIS 8 → Windows 2019 / IIS 10 신규 VM 이전.
외부 접속(HTTPS 7777)을 받아 내부 JBoss(WAS)로 전달하는 프록시 서버.
JBoss 연동 방식: **ARR(Application Request Routing) + URL Rewrite + Server Farm**

> 이 문서는 최종 구성(ARR) 기준이며 ISAPI 관련 작업은 제외함.

---

## 1. 구성 정보

| 구분 | 내용 |
|---|---|
| 사이트 | `PARTNER_JBOSS` (ID 2) |
| 바인딩 | `https 112.106.188.163:7777` (인증서 저장소 My, 해시 `d565e16758b5960aa33bd9858dec814fa7ba48b3`) |
| 사이트 루트 | `D:\jboss_connectors` |
| 기타 사이트 | Default Web Site (80) |
| 앞단 장비 | 요청 출발지 `172.21.0.136` |
| WAS(JBoss) | `10.227.30.111`, `10.227.30.112` |
| 도메인 | `partner.samsungsemi.com:7777` |

### 서버 IP

| 서버 | Service NIC (112.106.188.x/24) | Backup NIC | WAS 쪽 출발지 IP |
|---|---|---|---|
| 1번 TO-BE (IIS 10) | .21, .45, **.114**, .149, .163 | 192.168.92.195 | **.114** (SkipAsSource 설정) |
| 2번 AS-IS (IIS 8) | .22, .46, **.115**, .164, .235 | 192.168.92.196 | .115 |

- 두 서버의 IP가 겹치지 않아 동시 운영 가능.
- 10.227.x 대역은 별도 라우팅 없음 → 기본 게이트웨이 `112.106.188.1` 경유.
- 고정 라우트(양쪽 동일): `192.168.107.0` → `192.168.92.1`.

---

## 2. 작업 순서 요약

1. AS-IS 설정 백업 및 화면 캡처 (자동 백업/복원 스크립트는 appcmd 오류로 중단, **수동 비교 설정**으로 진행)
2. TO-BE IIS 역할/기능 설치
3. 사이트·바인딩·인증서·앱풀 수동 구성 (AS-IS 화면과 비교)
4. 구성 잠금 해제(overrideMode) 처리
5. 사이트 시작 / 자동 시작 설정
6. web.config 중복 항목(500.19) 수정
7. WAS 연결 출발지 IP 맞추기 (SkipAsSource)
8. ARR + URL Rewrite 프록시 구성
9. ARR Server Farm 으로 WAS 2대 로드밸런싱

---

## 3. 단계별 상세 및 명령어

> 모든 명령은 **관리자 권한 PowerShell** 에서 실행.
> (일반 권한에서 `iisreset` 실행 시 "액세스가 거부" 오류 + WAS/W3SVC 서비스가 멈춘 채 남음 → 관리자 창에서 `iisreset /start`)

```powershell
$ac = "$env:windir\system32\inetsrv\appcmd.exe"
```

### 3.1 백업 (변경 전 매번)

```powershell
$ts = Get-Date -f yyyyMMddHHmmss
& $ac add backup "before_$ts"                                   # applicationHost.config 백업
Copy-Item D:\jboss_connectors\web.config "D:\jboss_connectors\web.config.bak_$ts"

# 원복
& $ac list backup
& $ac restore backup "before_YYYYMMDDHHMMSS"
Copy-Item D:\jboss_connectors\web.config.bak_YYYYMMDDHHMMSS D:\jboss_connectors\web.config -Force
iisreset
```

### 3.2 AS-IS ↔ TO-BE 비교용 조회

```powershell
& $ac list site
& $ac list apppool /text:*
& $ac list vdir
& $ac list config "PARTNER_JBOSS" -section:system.webServer/httpErrors
& $ac list config "PARTNER_JBOSS" -section:system.webServer/handlers
& $ac list config -section:webFarms
& $ac list config -section:system.webServer/proxy
netsh http show sslcert ipport=112.106.188.163:7777
Get-WindowsFeature Web-* | Where-Object Installed | Format-Table Name, DisplayName
```

- 브라우저에서 IIS 버전 확인: 개발자도구(F12) > Network > 요청 선택 > Response Headers 의 `Server: Microsoft-IIS/10.0`

### 3.3 구성 잠금 해제 (overrideModeDefault=Deny)

- `unlock config` 실행 후에도 `overrideModeDefault` 는 계속 **Deny** 로 보이는 것이 정상.
  (전역값은 그대로 두고 `<location overrideMode="Allow">` 태그를 추가하는 방식이기 때문)
- 섹션 이름 오타 주의: `system.webServer/security/...` 형식 정확히 입력.

```powershell
& $ac unlock config -section:system.webServer/handlers
& $ac unlock config -section:system.webServer/modules
# 또는 잠금 해제 없이 applicationHost 에 직접 기록
& $ac set config "PARTNER_JBOSS" -section:<섹션> ... /commit:apphost
```

### 3.4 사이트 시작 / 자동 시작

증상: 접속 시 ERR_TOO_MANY_REDIRECTS → 첫 원인은 사이트가 **Stopped** 상태였음.

```powershell
& $ac start site "PARTNER_JBOSS"
& $ac set site "PARTNER_JBOSS" /serverAutoStart:true
& $ac list site "PARTNER_JBOSS"
```

### 3.5 web.config 중복 항목 수정 (HTTP 500.19, 0x800700b7)

원인: 상위(서버) 설정과 사이트 web.config 에 같은 항목이 중복 선언됨.
`D:\jboss_connectors\web.config` 에 `<remove>` 추가 (백업: `web.config.bak_20261212112906`).

```xml
<staticContent>
    <remove fileExtension=".jsp" />
    <mimeMap fileExtension=".jsp" mimeType="..." />
</staticContent>

<rewrite><outboundRules>
    <remove name="규칙이름 작성" />
    ...
</outboundRules></rewrite>

<tracing><traceFailedRequests>
    <remove path="*" />
    ...
</traceFailedRequests></tracing>
```

### 3.6 폴더 권한

```powershell
icacls D:\jboss_connectors /grant "IIS_IUSRS:(OI)(CI)RX" "IIS AppPool\PARTNER_JBOSS:(OI)(CI)RX"
```

### 3.7 WAS 연결 출발지 IP 맞추기 (SkipAsSource)

- 증상: TO-BE에서 WAS로 연결이 안 됨. AS-IS는 `.115` 를 출발지로 쓰는데 TO-BE는 `.21` 을 사용.
  → WAS 쪽 방화벽/ACL은 지정된 IP만 허용.
- 조치: Service NIC 에서 `.114` 만 출발지로 쓰도록 나머지 IP에 SkipAsSource=True 설정.
- 참고: `Test-NetConnection` 의 "출발지" 표시는 SkipAsSource 를 반영하지 않을 수 있음(연결 성공 여부로 판단).

```powershell
foreach ($ip in '112.106.188.21','112.106.188.45','112.106.188.149','112.106.188.163') {
    Set-NetIPAddress -IPAddress $ip -SkipAsSource $true
}
Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias Service | Sort IPAddress | ft IPAddress, SkipAsSource

# 라우팅 / 연결 확인
route print -4
Find-NetRoute -RemoteIPAddress 10.227.30.111 | Select-Object IPAddress, InterfaceAlias, NextHop
Test-NetConnection 10.227.30.111 -Port <WAS포트>
Test-NetConnection 10.227.30.112 -Port <WAS포트>
```

결과: `.114`=False, 나머지=True / WAS 2대 모두 연결 성공.

### 3.8 ARR + URL Rewrite 프록시

설치: URL Rewrite 2.1, Application Request Routing 3.0 (AS-IS 에 있던 "웹 플랫폼 설치 관리자"는 이 모듈들을 받던 도구. 폐쇄망이면 MSI 오프라인 설치)

```powershell
# 프록시 사용
& $ac set config -section:system.webServer/proxy /enabled:true /preserveHostHeader:true /timeout:00:02:00 /commit:apphost
& $ac list config -section:system.webServer/proxy
```

사이트 URL Rewrite 규칙 (PARTNER_JBOSS > URL 다시 쓰기)
- 처음 구성: `http://10.227.30.11x:<포트>/{R:1}` → WEB1→WAS1, WEB2→WAS2 1:1 연결 상태
- 변경 후: `http://JBOSS_FARM/{R:1}` (아래 3.9)

### 3.9 ARR Server Farm 로드밸런싱 (화면 설정)

목표: 각 WEB 이 WAS1, WAS2 로 분산 + 세션 고정

```
변경 전: WEB1 → WAS1      WEB2 → WAS2
변경 후: WEB1 ┬→ WAS1     WEB2 ┬→ WAS1
              └→ WAS2          └→ WAS2
```

IIS 관리자 > 서버 팜 > **JBOSS_FARM**

| 항목 | 설정 |
|---|---|
| 서버 | `10.227.30.111`, `10.227.30.112` 추가, 고급 설정 > applicationRequestRouting > httpPort = WAS 포트 |
| 부하 분산 | 가중 라운드 로빈 |
| 서버 선호도 | ☑ 클라이언트 선호도, 쿠키 `ARRAffinity` (세션 고정 - 필수) |
| 상태 검사 | URL `http://JBOSS_FARM/partner/identity/anonymous/loginPage.do`, 간격 30초, 제한 10초, URL 테스트 Pass 확인 |
| 프록시 | 시간 제한 120초 |
| 라우팅 규칙 | 팜 생성 시 자동 생성된 전역 규칙 `ARR_JBOSS_FARM_loadbalance` 삭제/사용 안 함 (80 사이트까지 모두 팜으로 보내므로). 사이트 규칙의 다시 쓰기 URL 을 `http://JBOSS_FARM/{R:1}` 로 변경 |
| 확인 | 모니터링 및 관리 화면에서 두 서버 요청 수가 모두 증가 |

동일 내용 명령어 버전:

```powershell
$farm = 'JBOSS_FARM'; $port = <WAS포트>
& $ac set config -section:webFarms "/+[name='$farm']" /commit:apphost
foreach ($ip in '10.227.30.111','10.227.30.112') {
    & $ac set config -section:webFarms "/+[name='$farm'].[address='$ip']" /commit:apphost
    & $ac set config -section:webFarms "/[name='$farm'].[address='$ip'].applicationRequestRouting.httpPort:$port" /commit:apphost
}
& $ac set config -section:webFarms "/[name='$farm'].applicationRequestRouting.loadBalancing.algorithm:WeightedRoundRobin" /commit:apphost
& $ac set config -section:webFarms "/[name='$farm'].applicationRequestRouting.affinity.useCookie:true" /commit:apphost
& $ac set config -section:webFarms "/[name='$farm'].applicationRequestRouting.affinity.cookieName:ARRAffinity" /commit:apphost
& $ac set config -section:webFarms "/[name='$farm'].applicationRequestRouting.healthCheck.url:http://$farm/partner/identity/anonymous/loginPage.do" /commit:apphost
& $ac set config -section:webFarms "/[name='$farm'].applicationRequestRouting.healthCheck.interval:00:00:30" /commit:apphost
& $ac set config -section:webFarms "/[name='$farm'].applicationRequestRouting.healthCheck.timeout:00:00:10" /commit:apphost

# WAS 점검 시 빼기 / 넣기
& $ac set config -section:webFarms "/[name='JBOSS_FARM'].[address='10.227.30.111'].enabled:false" /commit:apphost
& $ac set config -section:webFarms "/[name='JBOSS_FARM'].[address='10.227.30.111'].enabled:true"  /commit:apphost
```

**WEB1, WEB2 모두 같은 팜 이름·주소·포트로 동일하게 구성** (ARRAffinity 쿠키가 WAS 주소 기준이라, L4가 WEB1↔WEB2 를 바꿔 보내도 같은 WAS 로 고정됨)

---

## 4. 로그 확인 방법

- IIS 로그 위치: `C:\inetpub\logs\LogFiles\W3SVC2\` (사이트 ID 2)
- **IIS W3C 로그 시간은 UTC** → 한국시간 = 로그시간 + 9시간 (서버 시간 설정 문제 아님)
- 마지막 컬럼 순서: `상태 하위상태 win32 보낸바이트 받은바이트 소요ms`
  - `302 0 2` 반복 = 리다이렉트 루프 / win32 `64`, `995` = 클라이언트가 연결 끊음

```powershell
netsh http flush logbuffer                      # 버퍼에 있는 로그 즉시 기록
$lf = Get-ChildItem C:\inetpub\logs\LogFiles\W3SVC2 | Sort LastWriteTime | Select -Last 1
Get-Content $lf.FullName -Tail 30

# 10분 단위 상태코드 분포
Get-Content $lf.FullName | ? { $_ -notmatch '^#' } |
  % { $f = $_ -split ' '; '{0}  {1} {2} {3}' -f $f[1].Substring(0,4), $f[-6], $f[-5], $f[-4] } |
  Group-Object | Sort Name | Select -Last 40 Count, Name | ft -AutoSize

# 직접 호출 테스트
curl.exe -k -s -o NUL -w "%{http_code} %{time_total}s`n" -H "Host: partner.samsungsemi.com" "https://112.106.188.163:7777/partner/identity/anonymous/loginPage.do?_frameF=true"
```

---

## 5. 트러블슈팅 이력

| # | 증상 | 원인 | 조치 |
|---|---|---|---|
| 1 | 백업 스크립트 실행 시 sites.xml 미생성 | appcmd 출력 리다이렉트 따옴표 문제 | 스크립트 중단, 수동 비교 설정으로 전환 |
| 2 | "알 수 없는 구성 섹션" | 섹션 이름 오타 | 정확한 섹션명 사용 |
| 3 | unlock 후에도 Deny 표시 | location 태그 방식이라 정상 | `/commit:apphost` 사용 |
| 4 | ERR_TOO_MANY_REDIRECTS | 사이트 Stopped | 사이트 시작 + serverAutoStart |
| 5 | HTTP 500.19 (0x800700b7) | web.config 항목 중복 | `<remove>` 추가 |
| 6 | iisreset 액세스 거부, 서비스 정지 | 일반 권한 셸 | 관리자 셸에서 `iisreset /start` |
| 7 | WAS 연결 실패 | 출발지 IP가 AS-IS(.115)와 다름 | SkipAsSource 로 `.114` 고정 |
| 8 | WEB-WAS 1:1 고정 | 규칙이 WAS 1대만 지정 | ARR Server Farm 구성 |

---

## 6. 남은 작업 / 확인 사항

- [ ] WEB2 서버에 동일한 JBOSS_FARM 구성
- [ ] 모니터링 화면에서 WAS 2대 분산 확인
- [ ] 로그인 유지(세션 고정) 확인 - 로그인 후 여러 메뉴 이동
- [ ] WAS 1대 중지 시 헬스체크로 자동 제외되는지 확인
- [ ] HTTP/2: IIS 10 은 HTTPS 에서 기본 ON (IIS 8 은 없음). 이상 시 비활성화 후 재부팅
  ```powershell
  reg add HKLM\SYSTEM\CurrentControlSet\Services\HTTP\Parameters /v EnableHttp2Tls /t REG_DWORD /d 0 /f
  reg add HKLM\SYSTEM\CurrentControlSet\Services\HTTP\Parameters /v EnableHttp2Cleartext /t REG_DWORD /d 0 /f
  ```
- [ ] 최종 구성 백업: `& $ac add backup "final_20261212"`
