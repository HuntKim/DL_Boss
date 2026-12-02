# 작업 환경 준비 — oc CLI와 웹 콘솔

이관 작업(`export_resources.sh`, `mirror_images.sh`, `oc rsync` 등)을 **어디서, 어떻게 실행하는지** 정리한다.

## 1. 개념 정리

### 1.1 oc는 "클라이언트 프로그램"이다

```
 ┌───────────────┐        HTTPS (6443)        ┌──────────────────────────┐
 │  작업 PC       │ ─────────────────────────▶ │  OpenShift API 서버       │
 │  (oc, jq,     │                            │  api.<cluster>:6443      │
 │   skopeo)     │ ─────────────────────────▶ │  이미지 레지스트리 (443)   │
 └───────────────┘        HTTPS (443)         └──────────────────────────┘
        ▲
        │ 브라우저
 ┌───────────────┐        HTTPS (443)         ┌──────────────────────────┐
 │  웹 콘솔        │ ─────────────────────────▶ │  console-openshift-console│
 └───────────────┘                            │  .apps.<cluster>          │
                                              └──────────────────────────┘
```

- `oc`는 OpenShift **API 서버에 HTTPS로 요청을 보내는 클라이언트**다.
- **클러스터 노드(마스터/워커)에 SSH로 접속해서 실행하는 것이 아니다.**
  노드 접속은 클러스터 관리자 영역이며, 이번 이관(SDS 비협조)에서는 필요하지도, 가능하지도 않다.
- 웹 콘솔도 내부적으로 **같은 API**를 호출한다. 따라서 콘솔에서 할 수 있는 일은
  같은 권한으로 `oc`에서도 할 수 있다. (**콘솔 접속 가능 = oc 사용 가능**인 경우가 대부분)

### 1.2 실행 위치 비교

| 실행 위치 | 가능 여부 | 비고 |
|---|---|---|
| 작업 PC (Windows/Mac/Linux) | ✅ 권장 | API 주소(6443)로 네트워크 접속만 되면 됨 |
| 점프 서버 / Bastion (Linux) | ✅ 권장 | PC에서 6443 접속이 막혀 있을 때. 스크립트 실행 환경으로 가장 안정적 |
| 웹 콘솔 Web Terminal | △ | 관리자가 Web Terminal Operator를 설치한 경우만. 파일 업·다운로드 불편 |
| 웹 콘솔 YAML 탭 | △ | 리소스 1건씩 복사만 가능. 일괄 추출·이미지·데이터 반출 불가 |
| 클러스터 노드 SSH | ❌ | 클러스터 관리자 권한 필요 — 이번 작업 대상 아님 |

## 2. 접속 가능 여부 확인

작업할 PC(또는 점프 서버)에서 SDS·DS 각각에 대해 확인한다.

```bash
# API 서버 (oc 명령용)
curl -k -s -o /dev/null -w "%{http_code}\n" https://api.<cluster>:6443/version
#  → 200 / 401 / 403 : 네트워크 접속 OK (인증은 별도)
#  → 000 / timeout  : 방화벽·프록시 차단 → 점프 서버 사용 또는 방화벽 신청

# 이미지 레지스트리 (skopeo 이미지 반출용)
curl -k -s -o /dev/null -w "%{http_code}\n" https://default-route-openshift-image-registry.apps.<cluster>/v2/
#  → 401 : 외부 노출 + 접속 OK
#  → 000 / 404 / 503 : 레지스트리 외부 노출 안 됨 → 05 문서의 대안 참고
```

Windows PowerShell에서는:
```powershell
Test-NetConnection api.<cluster> -Port 6443
```

| 결과 | 판단 |
|---|---|
| 콘솔은 열리는데 6443이 막힘 | 콘솔은 443(apps 도메인), API는 6443이라 경로가 다름 → 점프 서버 사용 또는 6443 방화벽 신청 |
| SDS·DS를 한 PC에서 모두 접속 가능 | 온라인 방식(`mirror_images.sh online`) 가능 |
| 각각 다른 PC/망에서만 접속 가능 | 오프라인 방식(`export` → 반입 → `import`) 사용 |

## 3. 도구 설치

### 3.1 필요 도구

| 도구 | 용도 | 필수 여부 |
|---|---|---|
| `oc` | 리소스 조회·추출·배포, `oc rsync`, `oc exec` | 필수 |
| `jq` | `export_resources.sh`의 YAML 정제 | 필수 |
| `skopeo` | 이미지 반출·반입 (`mirror_images.sh`) | 이미지 이관 시 필수 |
| `rsync` | `oc rsync` 증분 복사 (없으면 tar 방식으로 동작) | 권장 |
| bash | 스크립트 실행 | 필수 (Windows는 WSL / Git Bash) |

> **oc 버전**: 클러스터 버전과 같거나 ±1 마이너 버전 이내를 권장한다.
> SDS·DS 버전이 다르면 **각 클러스터 콘솔에서 받은 oc 중 높은 버전**을 사용하거나 클러스터별로 구분해 사용한다.

### 3.2 oc 다운로드 — 웹 콘솔에서

1. 웹 콘솔 로그인
2. 오른쪽 위 **? (도움말)** → **Command Line Tools**
3. OS에 맞는 `oc` 다운로드 (Linux x86_64 / Mac / Windows)
4. 압축 해제 후 PATH에 등록

```bash
# Linux / 점프 서버
tar xzf oc.tar.gz
sudo mv oc /usr/local/bin/
oc version --client
```

```powershell
# Windows
# oc.zip 압축 해제 → oc.exe 를 C:\tools\ 등에 두고 시스템 환경변수 PATH에 추가
oc version --client
```

> 콘솔 메뉴에서 받을 수 없으면 Red Hat 미러(`mirror.openshift.com/pub/openshift-v4/clients/ocp/`)에서
> 클러스터와 같은 버전을 받는다. 폐쇄망이면 반입 절차를 거친다.

### 3.3 jq / skopeo / rsync

| OS | 설치 |
|---|---|
| RHEL 8/9 (점프 서버) | `sudo dnf install -y jq skopeo rsync` |
| Ubuntu / WSL | `sudo apt-get install -y jq skopeo rsync` |
| Mac | `brew install jq skopeo rsync` |
| Windows (Git Bash) | `jq.exe`만 PATH에 추가 가능. **skopeo는 Windows 네이티브 미지원** |

### 3.4 Windows 작업 PC 권장 구성

- **WSL2 (Ubuntu)** 설치 후 그 안에서 `oc`(Linux 버전), `jq`, `skopeo`, `rsync`를 모두 설치하고 작업한다.
- Git Bash는 `oc` + `jq`로 리소스 추출까지는 가능하지만, 이미지 반출(skopeo)은 불가하다.
- WSL 사용이 어려우면 **Linux 점프 서버**에서 작업하는 것이 가장 단순하다.

## 4. 로그인 — 콘솔에서 로그인 명령 복사

비밀번호 대신 **콘솔에서 발급한 토큰**으로 로그인하는 것이 일반적이다. (SSO/LDAP 연동 환경 포함)

1. 웹 콘솔 오른쪽 위 **사용자 이름** → **Copy login command**
2. 다시 로그인 화면이 나오면 로그인 → **Display Token**
3. 표시된 명령을 복사해 작업 PC 터미널에서 실행

```bash
oc login --token=sha256~xxxxxxxxxxxx --server=https://api.<cluster>:6443
oc whoami                     # 내 계정
oc whoami --show-server       # 접속 클러스터
oc projects                   # 접근 가능한 프로젝트(네임스페이스)
```

- 토큰은 **콘솔과 동일한 권한**을 가진다. 콘솔에서 보이는 프로젝트가 oc에서도 보인다.
- 토큰은 **만료 시간**이 있다(기본 24시간 내외, 클러스터 설정에 따름). 장시간 작업·이미지 반출 직전에는 다시 로그인한다.
- 사설 인증서로 `x509: certificate signed by unknown authority` 오류가 나면:
  - 권장: 사내 CA 인증서를 받아 `oc login ... --certificate-authority=<ca.crt>`
  - 임시: `--insecure-skip-tls-verify=true` (검증된 내부망에서만)

## 5. 두 클러스터 동시 사용 — 컨텍스트 분리

SDS와 DS를 오가며 작업하므로, **현재 어느 클러스터에 명령을 보내는지** 항상 명확해야 한다.
대상을 착각해 원본(SDS)에 apply/scale 하는 사고를 막기 위해 컨텍스트 이름을 붙인다.

```bash
# SDS 로그인 후 이름 지정
oc login --token=<SDS 토큰> --server=https://api.<sds>:6443
oc config rename-context $(oc config current-context) sds

# DS 로그인 후 이름 지정
oc login --token=<DS 토큰> --server=https://api.<ds>:6443
oc config rename-context $(oc config current-context) ds

# 전환 및 확인
oc config get-contexts
oc config use-context sds
oc whoami --show-server        # 명령 실행 전 습관적으로 확인
```

더 안전하게는 **클러스터별 kubeconfig 파일을 분리**한다.

```bash
export KUBECONFIG=~/.kube/config-sds   # 이 터미널은 SDS 전용
oc login --token=<SDS 토큰> --server=https://api.<sds>:6443

# 다른 터미널
export KUBECONFIG=~/.kube/config-ds    # 이 터미널은 DS 전용
```

> 터미널 프롬프트에 현재 클러스터를 표시해 두면 실수를 더 줄일 수 있다.
> ```bash
> PS1='[\u@\h $(oc config current-context 2>/dev/null | cut -c1-20)] \W\$ '
> ```

## 6. 웹 콘솔에서 할 수 있는 것 / 없는 것

### 6.1 YAML 탭 (수동 복사)

경로: **Workloads → Deployments → (리소스 선택) → YAML** 탭

- 리소스 1건의 YAML을 보고 복사·다운로드할 수 있다.
- 단, 클러스터 종속 필드(`uid`, `resourceVersion`, `status`, `managedFields` 등)가 그대로 포함되므로
  수동으로 지워야 한다. (`export_resources.sh`는 이를 자동 처리)
- 5개 컨테이너 × (Deployment, Service, Route, ConfigMap, Secret, PVC, SA …) 를 하나씩 복사해야 하므로
  **보조 수단**으로만 사용한다. (oc 사용이 정말 불가할 때)

### 6.2 Web Terminal (브라우저 내 터미널)

- 콘솔 상단에 **`>_`** 아이콘이 보이면 사용 가능 (관리자가 **Web Terminal Operator** 설치 시)
- 브라우저 안에서 `oc`, `jq` 등이 이미 설치된 터미널이 열린다. 로그인도 자동이다.
- 제약
  - 세션이 일정 시간 미사용 시 종료되고, 작업 파일이 유지되지 않을 수 있음
  - 스크립트 업로드·결과 파일 다운로드가 불편 (복사·붙여넣기 위주)
  - 이미지 반출(skopeo), 대용량 데이터 반출에는 부적합
- **활용**: 작업 PC에서 6443 접속이 막혔을 때 **권한 확인·리소스 조회** 용도로 사용

### 6.3 기능 비교

| 작업 | 웹 콘솔 (YAML 탭) | Web Terminal | 작업 PC / 점프 서버 oc |
|---|---|---|---|
| 리소스 조회 | ✅ | ✅ | ✅ |
| 리소스 1건 YAML 복사 | ✅ | ✅ | ✅ |
| 리소스 일괄 추출 (`export_resources.sh`) | ❌ | △ (스크립트 붙여넣기) | ✅ |
| 권한 확인 (`oc auth can-i`) | ❌ | ✅ | ✅ |
| 이미지 반출 (skopeo) | ❌ | ❌ | ✅ |
| 데이터 반출 (`oc rsync`) | ❌ | △ (터미널 내부까지만) | ✅ |
| DS 배포 (`oc apply`) | ✅ (YAML 붙여넣기 Import) | ✅ | ✅ |

## 7. 이관 작업 시작 전 체크리스트

- [ ] 작업 위치 결정: 작업 PC(WSL) / 점프 서버
- [ ] SDS API(6443) 접속 확인
- [ ] DS API(6443) 접속 확인
- [ ] SDS 레지스트리 외부 노출 및 접속 확인 (이미지 반출 시)
- [ ] `oc`, `jq`, `skopeo`, `rsync` 설치 및 버전 확인
- [ ] 콘솔 **Copy login command**로 SDS·DS 각각 로그인
- [ ] 컨텍스트 `sds` / `ds` 이름 지정 또는 kubeconfig 분리
- [ ] SDS 권한 확인 (`oc auth can-i --list -n <ns>`) → 결과로 1안/2안 판정 (`05` 문서)
- [ ] 반출 파일 저장 공간 확보, 반출 승인 절차 확인

## 8. 자주 나는 문제

| 증상 | 원인 | 조치 |
|---|---|---|
| `oc login` 시 timeout | 6443 방화벽 차단, 프록시 | 점프 서버 사용, `NO_PROXY`에 API 도메인 추가, 방화벽 신청 |
| `x509: certificate signed by unknown authority` | 사설 인증서 | `--certificate-authority=<ca.crt>` 또는 임시 `--insecure-skip-tls-verify` |
| `error: You must be logged in to the server (Unauthorized)` | 토큰 만료 | 콘솔에서 Copy login command 다시 실행 |
| `Error from server (Forbidden)` | 해당 리소스 권한 없음 | `oc auth can-i`로 확인, 05 문서의 대체 방안 적용 |
| `export_resources.sh: jq: command not found` | jq 미설치 | 3.3 참고 |
| Windows에서 스크립트 실행 시 `\r` 오류 | 줄바꿈(CRLF) 변환 | `dos2unix scripts/*.sh` 또는 `git config core.autocrlf input` 후 재체크아웃 |
| `oc rsync` 가 느리고 매번 전체 복사 | 컨테이너에 rsync 없음 (tar 방식) | 대용량이면 rsync 포함 임시 Pod 사용 (`03` 문서 STEP 6) |
