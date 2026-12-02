# SDS 비협조 시 이관 방안 (차선책)

## 1. 제약사항

- SDS OpenShift와 DS OpenShift는 **서로 다른 시스템이며 운영 주체도 다름**
- SDS 측 협조가 원활하지 않아 아래 방식은 **적용 불가**로 본다
  - 클러스터 간 직접 이관 (MTC, OADP 공용 S3, 클러스터 간 네트워크 연결)
  - SDS 클러스터 관리자 권한이 필요한 작업 (Operator 설치, SCC 조회/변경, `apirequestcounts` 조회 등)
  - SDS 측 담당자가 이미지·데이터를 대신 반출해 주는 방식

따라서 **우리가 가진 권한만으로 수행 가능한 방식**을 차선책으로 정의한다.

| 구분 | 1안. 네임스페이스 권한 기반 추출 | 2안. 소스 기반 재구축 |
|---|---|---|
| 적용 조건 | SDS 앱 네임스페이스에 `admin`/`edit` (최소 `view` + 레지스트리 pull) 권한 보유 | SDS 조회 권한 없음, 또는 레지스트리 pull/데이터 접근 차단 |
| SDS 협조 필요도 | 거의 없음 (기존 권한 사용) | 없음 |
| 운영 버전 재현성 | 높음 (동일 이미지 digest, 동일 설정) | 낮음 (재빌드·재작성으로 차이 발생 가능) |
| 작업량 | 중 | 상 |
| 검증 기간 | 표준 | 연장 필요 |
| 우선순위 | **1순위** | 1안 불가 시 (컨테이너 단위로 혼용 가능) |

> 5개 컨테이너를 **각각** 1안/2안으로 판정한다. 예: 4개는 1안, 레지스트리 접근이 막힌 1개만 2안.

### 1.1 권한 확인 (판정 기준)

SDS에 로그인해 아래를 확인한다.

```bash
oc login <SDS API URL>
NS=<namespace>

oc auth can-i --list -n $NS                       # 전체 권한 목록
oc auth can-i get deployments -n $NS              # 리소스 조회
oc auth can-i get secrets -n $NS                  # Secret 조회 (설정 이관에 필요)
oc auth can-i create pods/exec -n $NS             # oc exec / oc rsync (데이터 이관)
oc auth can-i get imagestreams/layers -n $NS      # 내부 레지스트리 pull
oc auth can-i patch deployments/scale -n $NS      # 전환 시 원본 중지
```

| 확인 항목 | 가능 | 불가 시 |
|---|---|---|
| deployments/configmaps 조회 | 1안 매니페스트 추출 | 2안 (매니페스트 신규 작성) |
| secrets 조회 | 1안 그대로 | 앱 담당자에게 설정값(접속정보 등) 별도 수령 |
| 레지스트리 pull | 1안 이미지 반출 | 2안 (소스 재빌드) |
| pods/exec | 1안 데이터 반출 | 앱 레벨 Export / DB 덤프 / 외부 DB 재연결 |
| deployments/scale | 전환 시 직접 원본 중지 | 전환 시점 SDS에 중지 요청 (최소 협조 항목) |

---

## 2. 1안 — 네임스페이스 권한 기반 추출 (권장)

### 2.1 개요

SDS **클러스터 관리자 없이**, 앱 네임스페이스에 부여된 **작업자 본인 권한**만으로
리소스·이미지·데이터를 작업 PC(또는 점프 서버)로 반출하고 DS에 반입한다.
두 클러스터가 서로 통신할 필요가 없으며, **작업 PC가 각 클러스터에 접속 가능**하기만 하면 된다.

```
[SDS 클러스터]                 [작업 PC / 점프서버]                 [DS 클러스터]
  네임스페이스  ── oc get ──▶   manifests/*.yaml  ── 정제/치환 ──▶  oc apply
  레지스트리    ── skopeo ──▶   image-archive/    ── skopeo ────▶  레지스트리
  PV 데이터     ── oc rsync ─▶  data-backup/      ── oc rsync ───▶  PV
           (SDS 측 접속)                                  (DS 측 접속)
```

> 작업 PC에서 SDS·DS 동시 접속이 안 되는 망 구조라면, SDS 접속 구간에서 반출한 파일을
> 승인된 반입 절차(망연계 시스템 등)로 DS 접속 구간에 옮긴다. 이 경우 `mirror_images.sh`의
> `export`/`import` 모드를 사용한다.

### 2.2 절차

**① 리소스 추출** — 사용자 권한으로 동작

```bash
oc config use-context sds
./scripts/export_resources.sh $NS ./manifests/$NS
```
- 권한이 없는 리소스 종류는 스크립트가 "조회 불가"로 표시하고 건너뜀 → 해당 항목은 수작업 보완
- SCC 정보는 클러스터 관리자 권한 없이도 **Pod 어노테이션**으로 확인 가능
  ```bash
  oc get pods -n $NS -o custom-columns=NAME:.metadata.name,SCC:.metadata.annotations.openshift\\.io/scc
  ```

**② 이미지 반출** — 내 토큰으로 레지스트리 pull

```bash
# SDS 내부 레지스트리 외부 노출 주소(Route) 확인
oc get route -n openshift-image-registry 2>/dev/null || echo "레지스트리 Route 조회 불가 → 아래 대안 참고"

skopeo login -u $(oc whoami) -p $(oc whoami -t) <SDS 레지스트리 주소>
./scripts/mirror_images.sh export ./manifests/$NS/images.txt ./image-archive
```
- `images.txt`의 주소가 클러스터 내부 주소(`image-registry.openshift-image-registry.svc:5000/...`)이면
  외부 노출 주소(`default-route-openshift-image-registry.apps.<sds도메인>/...`)로 바꿔서 실행
- 이미지가 외부 레지스트리(Harbor, Nexus 등)에 있으면 해당 레지스트리 계정으로 pull
- **레지스트리 외부 노출이 안 되어 있을 때 대안**
  - 이미지 원본이 사내 CI/CD 레지스트리에 있는지 앱 담당자에게 확인 → 그곳에서 pull
  - 불가 시 해당 컨테이너만 **2안**으로 전환

**③ 데이터 반출** — `oc rsync` / `oc exec`

```bash
oc rsync -n $NS <pod>:/data/ ./data-backup/<app>/              # 파일
oc exec -n $NS <db-pod> -- pg_dump -U <user> <db> > <app>.sql  # 컨테이너 내 DB (예시)
```
- `pods/exec` 권한이 없으면: 앱 Export 기능 / 외부 DB 직접 덤프 / 데이터 초기화 후 전환을 현업과 협의

**④ DS 반입·배포** — `03-이관-절차서.md` STEP 2~6과 동일

```bash
oc config use-context ds
./scripts/mirror_images.sh import ./image-archive <DS 레지스트리>/<ns>
oc apply -n <ns> -f manifests/...      # 치환 후 적용
oc rsync -n <ns> ./data-backup/<app>/ <dst-pod>:/data/
```

**⑤ 전환**
- 원본 중지는 `deployments/scale` 권한이 있으면 직접 수행(`replicas=0`)
- 권한이 없으면 전환 시점에 SDS에 **"스케일 0" 1건만** 요청 (최소 협조 항목)
- DNS/L4 전환은 SDS가 아닌 네트워크 담당 영역으로 진행

### 2.3 1안 주의사항

| 항목 | 내용 |
|---|---|
| 토큰 만료 | `oc whoami -t` 토큰은 수명이 짧음 → 이미지 반출 직전에 재로그인 |
| 반출 용량 | 이미지·데이터 합산 용량 사전 확인, 작업 PC 디스크 여유 확보 |
| 보안 | Secret·데이터 덤프는 암호화 저장, 작업 완료 후 작업 PC에서 삭제. **Git 커밋 금지** (`.gitignore` 적용됨) |
| 반출 승인 | 사내 보안 규정상 데이터·이미지 반출 승인이 필요한지 사전 확인 |
| 증분 동기화 | 상태 저장 앱은 전환 당일 증분 반출을 다시 해야 하므로 **SDS 권한이 전환일까지 유지**되어야 함 |

---

## 3. 2안 — 소스 기반 재구축

### 3.1 개요

SDS 클러스터에서 아무것도 가져오지 않고, **앱 담당자(개발팀)가 보유한 소스·설정**으로
DS에 새로 빌드·배포한다. SDS 권한이 전혀 없거나 이미지 반출이 막힌 컨테이너에 적용한다.

```
[앱 담당자]                         [DS 클러스터]
  소스 / Dockerfile  ── 빌드 ──▶   레지스트리
  설정값 / 환경변수  ── 작성 ──▶   ConfigMap / Secret
  운영 정보(화면/문서) ── 작성 ──▶  Deployment / Service / Route
  데이터             ── 앱 Export / DB 덤프 / 초기화
```

### 3.2 앱 담당자 수령 항목

| 항목 | 내용 | 비고 |
|---|---|---|
| 소스 저장소 | Git 주소, **운영 배포 기준 브랜치/태그/커밋** | 운영 버전과 동일 커밋 확보가 핵심 |
| 빌드 정의 | Dockerfile, 빌드 스크립트, 베이스 이미지 | 베이스 이미지가 DS에서 pull 가능한지 확인 |
| 의존성 | Maven/npm/pip 등 외부 저장소 접근 필요 여부 | DS 빌드 환경 폐쇄망 여부 확인 |
| 실행 설정 | 환경변수, 설정 파일, 포트, 실행 계정(UID) | |
| 접속 정보 | DB·외부 API 계정/엔드포인트 | Secret으로 등록, 문서·Git 기재 금지 |
| 리소스 | CPU/MEM requests·limits, replicas | OpenShift 콘솔 화면 캡처로 대체 가능 |
| 스토리지 | 필요 여부, 용량, 마운트 경로 | |
| 외부 연동 | 인/아웃바운드 대상 IP·포트 | 방화벽 신청 근거 |
| 헬스체크 | liveness/readiness 경로 | |
| 테스트 시나리오 | 주요 기능 검증 항목 | 병행 검증에 사용 |

### 3.3 절차

**① 빌드** — DS 쪽에서 수행

```bash
oc config use-context ds
# 방법 A: OpenShift BuildConfig (Docker 전략)
oc new-build <git-url>#<운영 태그> --strategy=docker --name=<app> -n <ns>
oc logs -f bc/<app> -n <ns>

# 방법 B: 사내 CI/CD 파이프라인에서 빌드 → DS 레지스트리 push
```
- DS 빌드 환경이 외부 Git·패키지 저장소에 접근 못 하면, 빌드 산출물(jar 등)이나 이미지 파일을
  반입해 사용

**② 매니페스트 작성**
- 앱 담당자 정보 + `02-사전조사-체크리스트.md` 양식 기반으로 신규 작성
- 이번 기회에 **DeploymentConfig 대신 Deployment**, 이미지 digest 고정, probe·resources 명시 등
  표준 형태로 작성
- 작성한 매니페스트는 `Openshift/manifests/<ns>/`에 보관 (Secret 제외)

**③ 데이터**

| 상황 | 방법 |
|---|---|
| 외부 DB/NAS 사용 | 이관 불필요, DS에서 접속만 (방화벽) |
| 앱 Export/Import 기능 존재 | 앱 기능으로 이관 |
| 컨테이너 내부 데이터, 접근 불가 | 현업과 협의: 초기화 후 신규 운영 / 앱 담당자가 덤프 제공 |

**④ 검증·전환** — `04-검증-및-전환-체크리스트.md` 적용. 단, 아래를 추가한다.
- **운영 버전 동일성 확인**: 화면 버전 정보, API 응답, 빌드 커밋 해시 비교
- **원본과 응답 비교 테스트**: 동일 요청에 대한 SDS/DS 응답 비교
- 병행 검증 기간을 1안 대비 **1주 이상 연장**

### 3.4 2안 리스크

| 리스크 | 대응 |
|---|---|
| 소스가 운영 버전과 다름 (핫픽스 미반영 등) | 운영 배포 커밋 확인, 앱 담당자 확인서 수령 |
| 운영 중 수동 변경된 설정 누락 | 콘솔 화면 캡처·환경변수 목록 수령, 응답 비교 테스트 |
| 베이스 이미지/의존성 버전 차이 | 버전 고정(태그·lock 파일) 빌드 |
| 데이터 이관 불가 | 사전에 현업 합의(초기화 범위·시점) 문서화 |

---

## 4. 일정 영향

| 구분 | 1안 | 2안 |
|---|---|---|
| 사전조사 | 권한 확인 포함 1주 | 앱 담당자 자료 수령 1~2주 |
| 이관 작업 (컨테이너당) | 1~2일 | 3~5일 (빌드 환경 구성 포함) |
| 병행 검증 | 3일 ~ 1주 | 1~2주 |

## 5. 의사결정 순서

```
SDS 네임스페이스 권한 확인
  ├─ 리소스 조회 + 레지스트리 pull 가능 ──▶ 1안
  │     └─ 데이터 접근(exec) 불가 ──▶ 1안 + 앱 레벨 데이터 이관
  ├─ 리소스 조회만 가능, 레지스트리 불가 ──▶ 매니페스트는 1안, 이미지는 2안(재빌드)
  └─ 권한 없음 ──▶ 2안
```
