# IIS 리버스 프록시 이전: Windows Server 2012 / IIS 8 → 2019 / IIS 10

외부 접속을 내부 서버로 전달하는 IIS 서버(ARR + URL Rewrite)를 신규 VM으로 옮기는 백업·적용 스크립트다.
**신규 서버도 기존 IP를 그대로 쓴다.** 그래서 바인딩, 앞단 NAT·L4, 내부 서버의 접근 허용 IP는 바꾸지 않는다.
대신 같은 IP를 두 서버가 동시에 쓸 수 없으므로 **2012를 내리고 2019를 올리는 전환(Cutover) 시간**이 필요하다.

| 파일 | 실행 서버 | 하는 일 |
|---|---|---|
| `Backup-IISProxy.ps1` | AS-IS 2012 | 설정·인증서·경로 정보·콘텐츠를 폴더 + zip으로 백업. 설정은 바꾸지 않음 |
| `Restore-IISProxy.ps1 -Phase Prepare` | TO-BE 2019 (임시 IP) | IIS·ARR·Rewrite 확인 → 인증서 → 콘텐츠 → 앱 풀·사이트 → 서버팜·프록시·Rewrite 규칙 → SSL 바인딩 → hosts. 사이트는 중지 상태로 둠 |
| `Restore-IISProxy.ps1 -Phase Cutover` | TO-BE 2019 (기존 IP) | 고정 경로 복원 → 앱 풀·사이트 기동 → 자동 검증 |
| `Restore-IISProxy.ps1 -Phase Verify` | TO-BE 2019 | 백업 요약과 개수 비교, 바인딩 응답, 내부 서버(백엔드) 연결 확인. 읽기 전용 |

## 백업 항목

| 구분 | 항목 | 2019 적용 방식 |
|---|---|---|
| IIS 전체 | `inetsrv\config`, appcmd 백업 | 통째로 덮지 않고 필요한 섹션만 병합 (2012와 2019는 모듈·스키마가 다름) |
| 사이트·앱 풀 | `appcmd list site/apppool /config /xml` | `appcmd add ... /in`로 그대로 가져옴 (ID·바인딩·로그 설정 포함) |
| 프록시 핵심 | ARR 서버팜(`webFarms`), `proxy`, URL Rewrite(전역 인바운드·아웃바운드·rewriteMaps·허용 서버 변수) | applicationHost.config에 섹션 단위로 병합 |
| 사이트별 설정 | `<location path="사이트">` (인증, IP 제한, 사이트 수준 규칙) | 병합 |
| 보안 | IP 제한, 동적 IP 제한, 사용자 정의 오류 페이지, siteDefaults(로그 필드 등) | 병합 |
| 인증서 | 개인 키 포함 PFX(`My`, `WebHosting`), 중간·루트 CA, 바인딩별 인증서 해시 | 가져온 뒤 바인딩에 다시 연결 |
| 경로 정보 | **hosts**, **고정 경로(PersistentRoutes)**, ipconfig, winhttp 프록시 | hosts는 Prepare, 고정 경로는 Cutover에서 복원 |
| 콘텐츠 | 사이트·가상 디렉터리 물리 경로 (사이트 web.config의 Rewrite 규칙 포함) | 같은 경로로 robocopy |
| 암호화 키 | `iisConfigurationKey`, `iisWasKey` | `-ImportConfigKeys` (앱 풀을 사용자 계정으로 돌릴 때만) |
| 참고용 | SCHANNEL(TLS), 방화벽, 설치 기능·프로그램, 예약 작업, .NET config | 기능은 같은 것 설치, 나머지는 비교만 |

## 진행 절차

### 사전 준비 (서비스 영향 없음)

1. **2012에서 백업을 실행한다.** 관리자 PowerShell에서 실행하고, 중간에 PFX 비밀번호를 입력한다.
   ```powershell
   .\Backup-IISProxy.ps1                # C:\migration_backup\<호스트명>_<일시>.zip
   ```
   실행이 끝나면 아래를 확인한다.
   - `backup.log`의 WARN·ERROR
   - `certs\cert_list.csv`에서 **개인 키를 내보내지 못한 인증서**. 바인딩에 쓰이는 인증서라면 원본 PFX를 확보하거나 재발급해야 한다.
   - 만료가 임박한 인증서
2. **2019 VM을 임시 IP로 준비한다.** 기존 IP와 충돌하지 않게 한다.
3. **설치 파일을 준비한다.** 폐쇄망이면 아래 MSI를 한 폴더에 모은다.
   - URL Rewrite 2.1: `rewrite_amd64_*.msi`
   - ARR 3.0: `requestRouter_amd64.msi`와 External Disk Cache MSI
4. **백업 zip을 2019로 옮겨 압축을 풀고 Prepare를 실행한다.**
   ```powershell
   .\Restore-IISProxy.ps1 -BackupDir D:\<백업폴더> -Phase Prepare -InstallerDir D:\iis_ext
   ```
   - IIS 기능을 설치한 뒤 재부팅이 필요하다고 나오면, 재부팅 후 같은 명령을 다시 실행한다.
   - 끝나면 개수 점검(PASS/FAIL)이 출력된다. 사이트는 중지 상태가 정상이다.
   - 앱 풀을 사용자 계정으로 돌리면 `-ImportConfigKeys`를 붙인다. 안 붙이면 계정 비밀번호를 다시 입력해야 한다.

### 전환 (서비스 중단 시간)

5. **2012를 내린다.** IIS를 중지하고 NIC를 비활성하거나 서버를 종료한다. 롤백할 수 있도록 서버는 지우지 않는다.
6. **2019의 IP를 기존 IP로 바꾼다.** 게이트웨이·DNS·서브넷도 2012와 같게 맞춘다(백업의 `reference\ipconfig_all.txt` 참고).
7. **Cutover를 실행한다.**
   ```powershell
   .\Restore-IISProxy.ps1 -BackupDir D:\<백업폴더> -Phase Cutover
   ```
   고정 경로 복원, 사이트 기동, 검증이 차례로 실행된다. 다음 항목을 확인한다.
   - 모든 사이트·앱 풀 기동
   - 서버팜·규칙 개수가 AS-IS와 같은지
   - 바인딩별 응답
   - **내부 서버(백엔드) 연결 PASS**
8. **외부에서 실제 URL로 접속해 본다.** 앞단 장비가 2012 MAC 주소를 ARP 캐시에 기억하고 있으면 몇 분간 접속이 안 될 수 있다. 오래가면 장비 담당자에게 ARP 갱신을 요청한다.

### 롤백

- 2019의 NIC를 비활성하고, 2012를 다시 켜서 NIC를 활성한다. IP가 같아 다른 곳은 바꿀 필요가 없다.
- 2019의 IIS 설정만 되돌리려면 `appcmd restore backup before_restore_<일시>`를 실행한다. 백업 이름은 Prepare 로그에 나온다.

## 확인·주의 사항

- **TLS 설정**: 2019는 기본적으로 TLS 1.2를 쓴다. 2012에서 TLS 1.0/1.1을 일부러 켜 두었다면 Prepare 로그에 그 내용이 표시된다.
  오래된 외부 클라이언트나 내부 서버가 TLS 1.0만 지원하면 `-ApplySchannel`로 같은 설정을 적용할 수 있다. 보안 정책을 확인한 뒤 결정하고, 적용 후에는 재부팅해야 한다.
- **타사 IIS 모듈**: 2012에만 있는 모듈은 Prepare 로그에 경고로 표시되며, 별도로 설치해야 한다.
- **방화벽**: 80/443은 IIS 설치 시 기본 규칙으로 열린다. 그 외 바인딩 포트는 스크립트가 인바운드 허용 규칙을 추가한다.
  2012의 방화벽 정책 전체는 `reference\firewall.wfw`에 참고용으로만 저장한다(통째로 가져오면 2019 기본 규칙을 덮어쓰기 때문).
- **보안**: 백업에는 인증서 개인 키와 IIS 암호화 키가 들어 있다. 이전이 끝나면 백업 폴더와 zip을 삭제한다.
- **검증 상태**: 이 환경에는 Windows가 없어 **스크립트를 실제로 실행해 보지 못했다(코드 검토만 함).**
  운영 서버 전에 같은 구성의 테스트 서버 1대에서 Backup → Prepare → Cutover를 먼저 돌려 볼 것을 권장한다.
