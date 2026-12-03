# 작업 환경 준비 — SDS는 oc, DS VKS는 kubectl

이관 작업을 **어디서, 어떤 도구로** 실행하는지 정리한다.
원본(SDS)은 OpenShift이므로 `oc`, 대상(DS)은 VKS이므로 `kubectl` + **vSphere 플러그인**을 사용한다.

## 1. 개념 정리

### 1.1 둘 다 "API에 접속하는 클라이언트"다

```
 ┌──────────────────┐   HTTPS 6443   ┌──────────────────────────────┐
 │  작업 PC           │ ─────────────▶ │ SDS OpenShift API             │  ← oc
 │  oc / kubectl     │                │ api.<sds>:6443               │
 │  kubectl-vsphere  │   HTTPS 443    ├──────────────────────────────┤
 │  jq / skopeo      │ ─────────────▶ │ DS Supervisor (로그인·토큰 발급) │  ← kubectl vsphere login
 │                   │   HTTPS 6443   ├──────────────────────────────┤
 │                   │ ─────────────▶ │ DS VKS 클러스터 API (VIP)      │  ← kubectl
 │                   │   HTTPS 443    ├──────────────────────────────┤
 │                   │ ─────────────▶ │ SDS 레지스트리 / DS Harbor      │  ← skopeo
 └──────────────────┘                └──────────────────────────────┘
```

- `oc`, `kubectl` 모두 **API 서버에 HTTPS로 요청을 보내는 클라이언트**다.
  노드(OpenShift 노드, VKS 노드 VM)에 SSH로 접속해서 실행하는 것이 아니다.
- **OpenShift 웹 콘솔**도 같은 API를 쓴다 → 콘솔 접속 가능하면 대부분 `oc`도 가능
- **VKS**는 OpenShift 같은 개발자용 웹 콘솔이 없다. vCenter(vSphere Client)에서 vSphere Namespace·클러스터
  상태를 볼 수 있지만, **워크로드 배포·조회는 kubectl이 기본**이다.

### 1.2 실행 위치 비교

| 실행 위치 | 가능 여부 | 비고 |
|---|---|---|
| 작업 PC (Windows/Mac/Linux) | ✅ 권장 | SDS 6443, DS Supervisor 443 / VKS 6443 접속 필요 |
| 점프 서버 / Bastion (Linux) | ✅ 권장 | PC에서 접속이 막힐 때, 스크립트 실행에 가장 안정적 |
| OpenShift 웹 콘솔 (SDS) | △ | 조회·YAML 1건 복사, Web Terminal(설치 시) |
| vCenter vSphere Client (DS) | △ | vSphere Namespace·VKS 클러스터 상태 조회, 플러그인 다운로드 페이지 확인 |
| 노드 SSH | ❌ | 관리자 영역, 이번 작업 대상 아님 |

### 1.3 oc vs kubectl 대응

| 작업 | SDS (oc) | DS VKS (kubectl) |
|---|---|---|
| 로그인 | `oc login --token=... --server=...` | `kubectl vsphere login --server=<Supervisor> ...` |
| 프로젝트/네임스페이스 전환 | `oc project <ns>` | `kubectl config set-context --current --namespace=<ns>` |
| 리소스 조회 | `oc get` | `kubectl get` (동일) |
| 파일 동기화 | `oc rsync` | 없음 → `kubectl cp` (tar) / rsync 포함 Pod |
| 레지스트리 토큰 | `oc whoami -t` | Harbor 계정 / Robot 계정 |
| 내 계정 확인 | `oc whoami` | `kubectl auth whoami` (K8s 1.28+) |
| 권한 확인 | `oc auth can-i` | `kubectl auth can-i` (동일) |

> `oc`는 `kubectl` 기능을 포함하므로 **`oc`로 VKS에 접속해 써도 표준 리소스 조작은 동작**한다.
> 단, 혼동 방지를 위해 이 문서에서는 DS는 `kubectl`로 통일한다.

## 2. 접속 가능 여부 확인

```bash
# SDS OpenShift API
curl -k -s -o /dev/null -w "%{http_code}\n" https://api.<sds>:6443/version

# DS Supervisor (vSphere 로그인 엔드포인트)
curl -k -s -o /dev/null -w "%{http_code}\n" https://<Supervisor 주소>/
# DS VKS 클러스터 API (로그인 후 kubeconfig의 server 주소)
curl -k -s -o /dev/null -w "%{http_code}\n" https://<VKS API VIP>:6443/version

# 레지스트리
curl -k -s -o /dev/null -w "%{http_code}\n" https://<SDS 레지스트리 외부 주소>/v2/
curl -k -s -o /dev/null -w "%{http_code}\n" https://<Harbor 주소>/api/v2.0/ping
```
- `200/401/403` → 네트워크 OK, `000`/timeout → 방화벽·프록시 차단

```powershell
Test-NetConnection api.<sds> -Port 6443
Test-NetConnection <Supervisor 주소> -Port 443
```

## 3. 도구 설치

### 3.1 필요 도구

| 도구 | 용도 | 대상 |
|---|---|---|
| `oc` | SDS 조회·추출·`oc rsync`·원본 스케일 | SDS |
| `kubectl` | VKS 배포·조회 | DS |
| `kubectl-vsphere` (vSphere 플러그인) | VKS 로그인 (vCenter SSO) | DS |
| `jq` | `export_resources.sh` 정제 | 공통 |
| `python3` + PyYAML | `convert_to_vks.py` 변환 | 공통 |
| `skopeo` | 이미지 반출(SDS) / Harbor 반입(DS) | 공통 |
| bash | 스크립트 실행 (Windows는 WSL) | 공통 |

> VCF 9 환경에서는 vSphere 플러그인 대신 **VCF CLI**(`vcf context create ...`)로 로그인하도록 안내될 수 있다.
> DS 관리자에게 **사용할 로그인 도구와 Supervisor 주소**를 먼저 확인한다.

### 3.2 oc (SDS 콘솔에서 다운로드)
1. SDS 웹 콘솔 → 오른쪽 위 **?** → **Command Line Tools**
2. OS에 맞는 `oc` 다운로드 → PATH 등록

### 3.3 kubectl + vSphere 플러그인 (DS Supervisor에서 다운로드)
1. 브라우저로 `https://<Supervisor 주소>` 접속 → **Kubernetes CLI Tools** 다운로드 페이지
   (vSphere Client: 워크로드 관리 → Namespace → 요약 → "CLI 도구 링크"로도 확인 가능)
2. OS별 `vsphere-plugin.zip` 다운로드 → 압축 해제 → `kubectl`, `kubectl-vsphere`를 PATH에 등록

```bash
# Linux / WSL
unzip vsphere-plugin.zip -d vsphere-plugin
sudo install vsphere-plugin/bin/kubectl vsphere-plugin/bin/kubectl-vsphere /usr/local/bin/
kubectl version --client
kubectl vsphere --help
```
> Supervisor에서 받은 `kubectl`을 쓰면 VKS 버전과 호환이 보장된다. 클러스터 버전과 ±1 마이너 이내 유지.

### 3.4 jq / skopeo / python
| OS | 설치 |
|---|---|
| RHEL 8/9 | `sudo dnf install -y jq skopeo rsync python3-pyyaml` |
| Ubuntu / WSL | `sudo apt-get install -y jq skopeo rsync python3-yaml` |
| Mac | `brew install jq skopeo rsync && pip3 install pyyaml` |

### 3.5 Windows 작업 PC
- **WSL2(Ubuntu)** 안에 Linux용 `oc`, `kubectl`, `kubectl-vsphere`, `jq`, `skopeo`, `python3-yaml`을 설치해 작업
- skopeo는 Windows 네이티브 미지원 → WSL 또는 Linux 점프 서버 필요

## 4. 로그인

### 4.1 SDS OpenShift — 콘솔에서 로그인 명령 복사
1. SDS 웹 콘솔 → 사용자 이름 → **Copy login command** → **Display Token**
2. 작업 PC 터미널에서 실행
```bash
oc login --token=sha256~xxxx --server=https://api.<sds>:6443
oc whoami; oc whoami --show-server; oc projects
```

### 4.2 DS VKS — vSphere 플러그인 로그인
vCenter SSO 계정(예: `user@vsphere.local` 또는 AD 계정)으로 로그인한다.

```bash
kubectl vsphere login \
  --server=<Supervisor 주소> \
  --vsphere-username <user@domain> \
  --tanzu-kubernetes-cluster-namespace <vSphere Namespace> \
  --tanzu-kubernetes-cluster-name <VKS 클러스터명> \
  [--insecure-skip-tls-verify]

kubectl config get-contexts
#  <Supervisor 주소>        ← Supervisor 컨텍스트 (vSphere Namespace 수준)
#  <vSphere Namespace>      ← vSphere Namespace 컨텍스트
#  <VKS 클러스터명>          ← 워크로드를 배포할 컨텍스트 ★
kubectl config use-context <VKS 클러스터명>
kubectl get ns
```

- 권한: vSphere Namespace에 **Edit** 권한이 있으면 해당 VKS 클러스터에서 `cluster-admin`에 준하는 권한을 받는 것이 일반적이다.
  View 권한만 있으면 배포가 안 되므로 DS 관리자에게 Edit 요청.
- 토큰 만료(통상 10시간 내외) 시 같은 명령으로 재로그인. 비밀번호 입력을 자동화하려면
  `export KUBECTL_VSPHERE_PASSWORD=...` (보안상 작업 후 `unset`)
- 사설 인증서 오류 시: vCenter/Supervisor CA를 작업 PC에 신뢰 등록, 임시로 `--insecure-skip-tls-verify`

## 5. 두 클러스터 동시 사용 — 컨텍스트 분리

SDS(`oc`)와 DS(`kubectl`)는 기본적으로 **같은 `~/.kube/config`를 공유**한다.
`kubectl vsphere login`이 컨텍스트를 추가·전환하므로, 모르는 사이에 대상이 바뀔 수 있다. **kubeconfig 파일 분리**를 권장한다.

```bash
# 터미널 A — SDS 전용
export KUBECONFIG=~/.kube/config-sds
oc login --token=<SDS 토큰> --server=https://api.<sds>:6443

# 터미널 B — DS VKS 전용
export KUBECONFIG=~/.kube/config-ds
kubectl vsphere login --server=<Supervisor> --vsphere-username <user> \
  --tanzu-kubernetes-cluster-namespace <vSphere NS> --tanzu-kubernetes-cluster-name <VKS 클러스터>
kubectl config use-context <VKS 클러스터>
```

한 파일을 쓸 경우 SDS 컨텍스트 이름을 바꿔 구분한다.
```bash
oc config rename-context $(oc config current-context) sds
```

프롬프트에 현재 컨텍스트 표시
```bash
PS1='[\u@\h $(kubectl config current-context 2>/dev/null | cut -c1-25)] \W\$ '
```

> **원본(SDS)에 apply/scale 하는 사고 방지**: SDS에 대해서는 조회·반출·전환 시 `scale`만 수행한다.
> `apply`/`delete`는 DS 터미널에서만 실행한다.

## 6. 콘솔/화면에서 할 수 있는 것

| 작업 | SDS OpenShift 콘솔 | DS vCenter (vSphere Client) | CLI |
|---|---|---|---|
| 리소스 조회 | ✅ | △ (클러스터·노드 VM·Namespace 수준) | ✅ |
| YAML 1건 복사 | ✅ (YAML 탭) | ❌ | ✅ |
| 일괄 추출 | ❌ | ❌ | ✅ (`export_resources.sh`) |
| 권한 확인 | ❌ | △ (Namespace 권한 화면) | ✅ |
| 이미지 반출·반입 | ❌ | ❌ (Harbor UI에서 조회만) | ✅ (skopeo) |
| 배포 | ✅ (Import YAML) | ❌ | ✅ |
| CLI 도구 다운로드 | ✅ (Command Line Tools) | ✅ (Supervisor 페이지) | - |

## 7. 이관 작업 시작 전 체크리스트

- [ ] 작업 위치 결정: 작업 PC(WSL) / 점프 서버
- [ ] SDS API(6443) 접속, DS Supervisor(443)·VKS API(6443) 접속 확인
- [ ] SDS 레지스트리 외부 노출, DS Harbor 접속 확인
- [ ] `oc`, `kubectl`, `kubectl-vsphere`, `jq`, `skopeo`, `python3-yaml` 설치
- [ ] DS 관리자에게 Supervisor 주소, vSphere Namespace, VKS 클러스터명, 로그인 도구(플러그인/VCF CLI) 확인
- [ ] SDS 로그인(콘솔 토큰), DS 로그인(vSphere SSO) 각각 성공
- [ ] kubeconfig 분리 (`config-sds` / `config-ds`)
- [ ] SDS 권한 확인 → 1안/2안 판정 (`05` 문서)
- [ ] DS vSphere Namespace **Edit** 권한 확인 (`kubectl auth can-i create deployments -n <ns>`)
- [ ] 반출 파일 저장 공간, 반출 승인 절차 확인

## 8. 자주 나는 문제

| 증상 | 원인 | 조치 |
|---|---|---|
| `oc login` timeout | SDS 6443 차단 | 점프 서버, 방화벽 신청 |
| `kubectl vsphere login` 인증 실패 | SSO 계정 형식(`user@domain`), 권한 없음 | 계정 형식 확인, vSphere Namespace 권한 요청 |
| 로그인은 되는데 VKS 컨텍스트가 없음 | `--tanzu-kubernetes-cluster-name` 누락, 클러스터 권한 없음 | 옵션 추가, DS 관리자 확인 |
| `x509: certificate signed by unknown authority` | 사설 인증서 | CA 신뢰 등록 / 임시 `--insecure-skip-tls-verify` |
| `Unauthorized` (작업 도중) | 토큰 만료 | 재로그인 |
| `Forbidden` | 권한 부족 | `kubectl auth can-i` 확인, View → Edit 요청 |
| 엉뚱한 클러스터에 명령 실행 | 컨텍스트 공유 | kubeconfig 분리, 프롬프트 표시 |
| Windows에서 스크립트 `\r` 오류 | CRLF | `dos2unix scripts/*.sh scripts/*.py` |
