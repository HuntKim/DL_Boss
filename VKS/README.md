# 컨테이너 이관 (SDS OpenShift → DS VKS)

SDS K8s **OpenShift** 클러스터에서 운영 중인 컨테이너(워크로드) 5개를
DS **VKS (VMware vSphere Kubernetes Service)** 클러스터로 이관하기 위한 방안·절차·체크리스트 모음.

> `Openshift/` 폴더(대상이 DS OpenShift인 경우)를 기반으로, **대상 플랫폼을 VKS로 변경**하여 재작성한 문서다.
> OpenShift → VKS는 **플랫폼이 바뀌는 이관**이므로 OpenShift 전용 리소스(Route, DeploymentConfig,
> ImageStream, SCC 등)를 표준 Kubernetes 리소스로 **변환**하는 작업이 추가된다 (`07` 문서).

## 문서 구성

| 파일 | 내용 |
|---|---|
| [01-이관-방안.md](01-이관-방안.md) | 이관 전략, OpenShift↔VKS 차이, 단계별 계획, 일정, 리스크, 롤백 기준 |
| [02-사전조사-체크리스트.md](02-사전조사-체크리스트.md) | SDS/DS 환경 비교, 5개 컨테이너별 인벤토리 수집 양식 |
| [03-이관-절차서.md](03-이관-절차서.md) | 추출 → 이미지(Harbor) → 변환 → 배포 → 데이터 → 전환 명령어 |
| [04-검증-및-전환-체크리스트.md](04-검증-및-전환-체크리스트.md) | 병행운영 검증, 전환(Cut-over) 당일 체크리스트, 롤백 절차 |
| [05-Plan-B.md](05-Plan-B.md) | **Plan. B** — SDS 비협조 시 1안 네임스페이스 권한 기반 추출 / 2안 소스 기반 재구축 |
| [06-작업환경-준비-CLI.md](06-작업환경-준비-CLI.md) | SDS는 `oc`, DS는 `kubectl` + vSphere 플러그인 — 설치, 로그인, 컨텍스트 분리 |
| [07-리소스-변환-가이드.md](07-리소스-변환-가이드.md) | **OpenShift → VKS 리소스 변환 규칙** (Route→Ingress, DC→Deployment, SCC→PSA 등) |
| [scripts/export_resources.sh](scripts/export_resources.sh) | SDS 네임스페이스 리소스를 클러스터 종속 필드 제거 후 YAML로 추출 |
| [scripts/mirror_images.sh](scripts/mirror_images.sh) | SDS 레지스트리 이미지를 DS Harbor로 복제 (온라인/오프라인 모드) |
| [scripts/convert_to_vks.py](scripts/convert_to_vks.py) | 추출한 OpenShift 매니페스트를 VKS용 표준 Kubernetes 매니페스트로 1차 자동 변환 |

## 이관 요약

- **방식**: 매니페스트 재배포 + **OpenShift → 표준 K8s 리소스 변환** + 이미지 미러링(→ Harbor) + 데이터 별도 이관,
  **병행 운영 후 DNS/LB 전환(Blue-Green)**
- **단위**: 5개 컨테이너를 2개 웨이브로 나눔 (Pilot 1개 → 나머지 4개)
- **제약**: SDS·DS는 운영 주체가 다르고 SDS 협조가 어려움 → 클러스터 간 직접 이관 불가, **작업자 권한만으로 반출·반입** (`05` 참고)
- **원칙**: 원본(SDS)은 전환 후 일정 기간 `replicas=0`으로 보존 → 즉시 롤백 가능

## 진행 상태

| 단계 | 상태 |
|---|---|
| 0. 사전조사 (인벤토리 작성) | ⬜ 대기 |
| 1. 대상(DS VKS) 환경 준비 | ⬜ 대기 |
| 2. 이미지 이관 (→ Harbor) | ⬜ 대기 |
| 3. 매니페스트 변환·배포 | ⬜ 대기 |
| 4. 데이터 이관 | ⬜ 대기 |
| 5. 병행 운영 검증 | ⬜ 대기 |
| 6. 전환 (Cut-over) | ⬜ 대기 |
| 7. 안정화 및 원본 정리 | ⬜ 대기 |
