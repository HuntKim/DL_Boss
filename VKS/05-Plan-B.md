# Plan. B

## 1. 제약사항

- SDS OpenShift와 DS VKS는 **서로 다른 시스템(플랫폼도 다름)이며 운영 주체도 다름**
- SDS 측 협조가 원활하지 않아 아래 방식은 **적용 불가**로 본다
  - 클러스터 간 직접 이관 (공용 S3 기반 Velero 백업·복원, 클러스터 간 네트워크 연결)
  - SDS 클러스터 관리자 권한이 필요한 작업 (Operator 설치, SCC 조회/변경 등)
  - SDS 측 담당자가 이미지·데이터를 대신 반출해 주는 방식
- 참고: MTC는 OpenShift ↔ OpenShift 전용이라 대상이 VKS인 경우 애초에 사용할 수 없다.

따라서 **우리가 가진 권한만으로 수행 가능한 방식**을 차선책으로 정의한다.
DS(VKS) 측은 우리 쪽 운영 주체이므로 vSphere/VKS 관리자에게 필요한 권한·자원을 정상 요청한다.

| 구분 | 1안. 네임스페이스 권한 기반 추출 | 2안. 소스 기반 재구축 |
|---|---|---|
| 적용 조건 | SDS 앱 네임스페이스에 `admin`/`edit` (최소 `view` + 레지스트리 pull) 권한 보유 | SDS 조회 권한 없음, 또는 레지스트리 pull/데이터 접근 차단 |
| SDS 협조 필요도 | 거의 없음 (기존 권한 사용) | 없음 |
| 운영 버전 재현성 | 높음 (동일 이미지 digest, 동일 설정) | 낮음 (재빌드·재작성으로 차이 가능) |
| VKS 변환 작업 | 추출 매니페스트를 `convert_to_vks.py`로 변환 | 처음부터 표준 K8s 매니페스트로 작성 |
| 작업량 | 중 | 상 |
| 우선순위 | **1순위** | 1안 불가 시 (컨테이너 단위 혼용 가능) |

> 5개 컨테이너를 **각각** 1안/2안으로 판정한다.

### 1.1 권한 확인 (판정 기준) — SDS

```bash
oc login <SDS API URL>      # 콘솔 Copy login command 사용 (06 문서)
NS=<namespace>

oc auth can-i --list -n $NS
oc auth can-i get deployments -n $NS
oc auth can-i get deploymentconfigs -n $NS
oc auth can-i get secrets -n $NS
oc auth can-i create pods/exec -n $NS
oc auth can-i get imagestreams/layers -n $NS      # 내부 레지스트리 pull
oc auth can-i patch deployments/scale -n $NS
```

| 확인 항목 | 가능 | 불가 시 |
|---|---|---|
| 워크로드/설정 조회 | 1안 매니페스트 추출 | 2안 (매니페스트 신규 작성) |
| secrets 조회 | 1안 그대로 | 앱 담당자에게 설정값 별도 수령 |
| 레지스트리 pull | 1안 이미지 반출 → Harbor | 2안 (소스 재빌드 → Harbor) |
| pods/exec | 1안 데이터 반출 | 앱 레벨 Export / DB 덤프 / 외부 DB 재연결 |
| scale | 전환 시 직접 원본 중지 | 전환 시점 SDS에 "스케일 0" 1건만 요청 (최소 협조) |

---

## 2. 1안 — 네임스페이스 권한 기반 추출 (권장)

### 2.1 개요

SDS **클러스터 관리자 없이** 작업자 본인 권한으로 리소스·이미지·데이터를 작업 PC(또는 점프 서버)로
반출하고, OpenShift 전용 리소스를 **변환**한 뒤 DS VKS에 반입한다.

```
[SDS OpenShift]              [작업 PC / 점프서버]                         [DS VKS]
 네임스페이스 ── oc get ──▶  manifests/ ── convert_to_vks.py + 보정 ──▶  kubectl apply
 레지스트리   ── skopeo ──▶  image-archive/ ──────── skopeo ──────────▶  Harbor
 PV 데이터    ── oc rsync ─▶ data-backup/ ───── kubectl cp / rsync Pod ─▶  PVC
          (oc 사용)                                               (kubectl 사용)
```

> 작업 PC에서 SDS·DS 동시 접속이 안 되면, SDS 구간에서 반출한 파일을 승인된 반입 절차(망연계 등)로
> DS 구간에 옮긴다 (`mirror_images.sh export/import`).

### 2.2 절차

**① 리소스 추출 (SDS, oc)**
```bash
oc config use-context sds
./scripts/export_resources.sh $NS ./manifests/$NS
oc get pods -n $NS -o custom-columns=NAME:.metadata.name,SCC:.metadata.annotations.openshift\\.io/scc
for p in $(oc get pods -n $NS -o name); do echo "$p: $(oc exec -n $NS $p -- id 2>/dev/null)"; done
```
- 권한 없는 리소스 종류는 "조회 불가"로 표시 → 수작업 보완

**② 이미지 반출 (SDS) → Harbor 반입 (DS)**
```bash
skopeo login -u $(oc whoami) -p $(oc whoami -t) <SDS 레지스트리 외부 주소>
./scripts/mirror_images.sh export ./manifests/$NS/images.txt ./image-archive
# (DS 구간)
skopeo login -u '<Harbor robot 계정>' <Harbor 주소>
./scripts/mirror_images.sh import ./image-archive <Harbor 주소>/<프로젝트>
```
- 레지스트리 외부 노출이 안 되어 있으면: 이미지 원본이 사내 CI/CD 레지스트리에 있는지 확인 → 그곳에서 pull,
  불가 시 해당 컨테이너만 **2안**
- 반출 후 **이미지 USER 확인** → root면 VKS PSA 대응 필요 (`07` 문서 3장)

**③ 변환**
```bash
python3 scripts/convert_to_vks.py manifests/$NS vks-manifests/$NS --registry-map ... --host-suffix-map ...
```
- `CONVERSION_REPORT.md`의 `[확인 필요]` 항목 보정 (`07` 문서)

**④ 데이터 반출 (SDS) → 반입 (DS)**
```bash
oc rsync -n $NS <pod>:/data/ ./data-backup/<app>/
# (DS) data-loader 임시 Pod + kubectl cp — 03 문서 STEP 6
```
- 앱 실행 UID로 다시 쓰여지도록 `runAsUser`/`fsGroup`을 맞춘 임시 Pod에서 복사

**⑤ VKS 배포·검증·전환** — `03` 문서 STEP 5~7, `04` 문서

### 2.3 1안 주의사항

| 항목 | 내용 |
|---|---|
| 토큰 만료 | `oc whoami -t` 토큰 수명이 짧음 → 반출 직전 재로그인. VKS(`kubectl vsphere login`) 토큰도 만료(통상 10시간 내외) 있음 |
| 반출 용량 | 이미지·데이터 합산 용량 확인, 작업 PC 디스크 확보 |
| 보안 | Secret·덤프는 암호화 저장, 작업 후 삭제. **Git 커밋 금지** (`.gitignore` 적용) |
| 반출 승인 | 사내 보안 규정상 반출 승인 필요 여부 확인 |
| 증분 동기화 | 상태 저장 앱은 전환 당일 재반출 필요 → **SDS 권한이 전환일까지 유지**되어야 함 |

---

## 3. 2안 — 소스 기반 재구축

### 3.1 개요

SDS에서 아무것도 가져오지 않고, **앱 담당자(개발팀)가 보유한 소스·설정**으로 이미지를 빌드해
Harbor에 넣고, **처음부터 VKS용 표준 Kubernetes 매니페스트**로 배포한다.
OpenShift 전용 리소스를 변환할 필요가 없다는 장점이 있다.

```
[앱 담당자]                         [DS]
  소스 / Dockerfile  ── CI 빌드 ──▶  Harbor
  설정값 / 환경변수  ── 작성 ────▶  ConfigMap / Secret
  운영 정보(화면/문서) ── 작성 ───▶ Deployment / Service / Ingress (표준 K8s)
  데이터             ── 앱 Export / DB 덤프 / 초기화
```

### 3.2 앱 담당자 수령 항목

| 항목 | 내용 | 비고 |
|---|---|---|
| 소스 저장소 | Git 주소, **운영 배포 기준 브랜치/태그/커밋** | 운영 버전과 동일 커밋 확보가 핵심 |
| 빌드 정의 | Dockerfile, 빌드 스크립트, 베이스 이미지 | **non-root USER 지정 여부** 확인 (VKS PSA) |
| 의존성 | Maven/npm/pip 등 외부 저장소 접근 | DS 빌드 환경 폐쇄망 여부 |
| 실행 설정 | 환경변수, 설정 파일, 포트, 실행 계정(UID) | |
| 접속 정보 | DB·외부 API 계정/엔드포인트 | Secret 등록, 문서·Git 기재 금지 |
| 리소스 | CPU/MEM requests·limits, replicas | 콘솔 화면 캡처로 대체 가능 |
| 스토리지 | 필요 여부, 용량, 마운트 경로, RWX 여부 | |
| 외부 노출 | 현재 Route host, TLS 방식 | Ingress 설계 근거 |
| 외부 연동 | 인/아웃바운드 IP·포트 | 방화벽 신청 근거 |
| 헬스체크 | liveness/readiness 경로 | |
| 테스트 시나리오 | 주요 기능 검증 항목 | 병행 검증용 |

### 3.3 절차

**① 빌드** — VKS에는 OpenShift BuildConfig가 없으므로 **CI/CD 파이프라인**에서 빌드
```bash
# 예: 빌드 서버(podman/buildah)에서
podman build -t <Harbor>/<프로젝트>/<app>:<운영 태그> .
podman push <Harbor>/<프로젝트>/<app>:<운영 태그>
```
- Dockerfile에 **숫자 UID의 non-root USER** 지정 권장 (예: `USER 1001`) → PSA restricted 통과
- OpenShift용 이미지 관례(group 0 쓰기 권한)는 VKS에서도 무해하므로 유지 가능

**② 매니페스트 작성** — `07` 문서의 표준 템플릿(Deployment + Service + Ingress, restricted securityContext) 사용
- 작성한 매니페스트는 `VKS/manifests/<ns>/`에 보관 (Secret 제외)

**③ 데이터**

| 상황 | 방법 |
|---|---|
| 외부 DB/NAS 사용 | 이관 불필요, VKS에서 접속만 (방화벽) |
| 앱 Export/Import 기능 존재 | 앱 기능으로 이관 |
| 컨테이너 내부 데이터, 접근 불가 | 현업 협의: 초기화 후 신규 운영 / 앱 담당자 덤프 제공 |

**④ 검증·전환** — `04` 문서 + 아래 추가
- **운영 버전 동일성 확인**: 화면 버전 정보, API 응답, 빌드 커밋 해시 비교
- **원본과 응답 비교 테스트**: 동일 요청에 대한 SDS/VKS 응답 비교
- 병행 검증 기간을 1안 대비 **1주 이상 연장**

### 3.4 2안 리스크

| 리스크 | 대응 |
|---|---|
| 소스가 운영 버전과 다름 (핫픽스 미반영 등) | 운영 배포 커밋 확인, 앱 담당자 확인서 |
| 운영 중 수동 변경 설정 누락 | 콘솔 화면 캡처·환경변수 목록 수령, 응답 비교 테스트 |
| 베이스 이미지/의존성 버전 차이 | 태그·lock 파일 고정 빌드 |
| 데이터 이관 불가 | 초기화 범위·시점 현업 합의 문서화 |

---

## 4. 일정 영향

| 구분 | 1안 | 2안 |
|---|---|---|
| 사전조사 | 권한 확인 포함 1주 | 앱 담당자 자료 수령 1~2주 |
| 이관 작업 (컨테이너당) | 2~3일 (변환 포함) | 3~5일 (빌드 파이프라인 구성 포함) |
| 병행 검증 | 1주 | 1~2주 |

## 5. 의사결정 순서

```
SDS 네임스페이스 권한 확인
  ├─ 리소스 조회 + 레지스트리 pull 가능 ──▶ 1안
  │     └─ 데이터 접근(exec) 불가 ──▶ 1안 + 앱 레벨 데이터 이관
  ├─ 리소스 조회만 가능, 레지스트리 불가 ──▶ 매니페스트는 1안(변환), 이미지는 2안(재빌드 → Harbor)
  └─ 권한 없음 ──▶ 2안
```
