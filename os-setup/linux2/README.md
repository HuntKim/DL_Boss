# os-setup/linux2 — WEB/WAS HA 구성 (VM1 ~ VM3)

`os-setup/linux`와 같은 구조와 원칙(호스트별 env, manifest 기반 롤백, 단계별
apply · verify · rollback)을 그대로 따르면서, **nginx(WEB) 3대 + tomcat(WAS) 3대
HA 구성** 단계를 추가한 버전이다. 계정·OS 파라미터·스토리지·권한 모듈의 상세
설계 원칙은 [`../linux/README.md`](../linux/README.md)와 같다.

| 단계 | 내용 | 스크립트 |
|---|---|---|
| 1 | 유저 · 그룹 · 권한, OS 파라미터 | `account/`, `os-parameter/`, `permission/` |
| 2 | 파일시스템 · 볼륨그룹 (LVM) | `storage/` |
| 3 | SW 설치: JDK 1.8.0_212, tomcat 9, nginx, Vue.js 2, Redis, Oracle 19c Client(설치형/복제형) | `sw_modules/setup_sw.sh` |
| 4 | **WEB ↔ WAS 연동 + HA 구성** (톰캣 컨테이너 5개, 세션 복제, nginx 분산, VIP) | `ha/web_was_ha_apply.sh` |
| 5 | 검증 (동작 확인 샘플 페이지 포함) | `init.sh verify`, `ha/web_was_ha_verify.sh` |

## 구성도

```
                         사용자
                           │
                 WEB VIP (keepalived, 선택)  ─ 또는 L4/Cloud LB
          ┌────────────────┼────────────────┐
     VM1 nginx:80     VM2 nginx:80     VM3 nginx:80        ← WEB 1,2,3 (어느 노드가 받아도 동일 설정)
          │  /svc1/ ~ /svc5/ 를 서비스별 upstream 으로 분산 (VM1~3 같은 번호 컨테이너)
   ┌──────┴───────────────┬──────────────────────┐
 VM1 tomcat               VM2 tomcat              VM3 tomcat              ← WAS 1,2,3
  c1 :8081 /svc1  <──세션복제(4101)──>  c1 :8081  <──>  c1 :8081
  c2 :8082 /svc2  <──세션복제(4102)──>  c2 :8082  <──>  c2 :8082
  c3 :8083 /svc3  <──세션복제(4103)──>  c3 :8083  <──>  c3 :8083
  c4 :8084 /svc4  <──세션복제(4104)──>  c4 :8084  <──>  c4 :8084
  c5 :8085 /svc5  <──세션복제(4105)──>  c5 :8085  <──>  c5 :8085
```

- **톰캣 컨테이너** = 톰캣 인스턴스. 바이너리(`CATALINA_HOME=/app/was/tomcat9`)는 1벌만 설치하고,
  컨테이너 5개는 각자 `CATALINA_BASE=/app/was/instances/c1~c5`를 갖는다. 톰캣을 패치할 때 1곳만 바꾸면 된다.
- 컨테이너마다 **다른 서비스**를 deploy한다. 서비스명이 곧 컨텍스트 경로가 되고, nginx 경로도 같다(`/svc1/` → c1).
- **세션 복제**는 같은 번호 컨테이너끼리만 묶는다(VM1 c1 ↔ VM2 c1 ↔ VM3 c1).
  멀티캐스트를 쓰지 않는 정적 멤버(StaticMembershipService) 방식이라 클라우드망에서도 동작한다.
- **nginx**는 서비스별 upstream으로 3대에 고르게 분산하고, 응답이 없는 WAS는 자동으로 빼고 나머지로 재시도한다.
  세션이 복제되므로 sticky 세션 없이도 로그인 상태가 유지된다.
- **WEB HA**: `WEB_VIP`를 지정하면 keepalived가 VIP를 VM1(MASTER) → VM2 → VM3 순으로 넘긴다.
  VRRP는 unicast로 보낸다. 비워 두면 keepalived 없이 앞단 L4/Cloud LB가 3대로 분산하는 구성이다.

## 디렉터리 구조 (linux 대비 추가·변경분)

```
os-setup/linux2/
├── init.sh                     # apply: 계정→OS파라미터→스토리지→권한→SW→[HA]→모니터링
│                               # verify: 4단계 + HA 검증 / rollback: HA → 4단계 역순
├── config/
│   ├── ha/
│   │   ├── web_was_ha.env                  # ★ HA 구성 정의 (노드, 포트, 컨테이너, 경로)
│   │   └── web_was_ha.local.env.template   # 사이트별 실제 값(IP 등) 예시 → .local.env 로 복사 (git 제외)
│   ├── os_env/hawebwas0{1,2,3}.env.template  # VM1~3 계정/스토리지/권한 (복사 후 사용, git 제외)
│   ├── env/hawebwas0{1,2,3}.env              # SW 설치 경로 오버라이드 (HA 정의를 그대로 참조)
│   ├── os_param_profiles/WEB-WAS-HA.param.conf
│   └── sw_mapping_linux.txt                  # VM1~3 설치 SW 목록
├── sw_modules/
│   ├── install_tomcat.sh       # 신규 - Tomcat 9 바이너리 설치
│   ├── install_vue.sh          # 신규 - Vue.js 2 (vue.min.js) 배치, 선택적으로 Vue CLI
│   └── setup_sw.sh             # oracle_clone_* → install_oracle2.sh(복제형) 분기 추가
└── ha/
    ├── ha_common.sh            # 설정 로드(환경변수 우선), 현재 노드 판별
    ├── web_was_ha_apply.sh     # 컨테이너 생성, server.xml/클러스터, nginx, keepalived, systemd, 방화벽
    ├── web_was_ha_verify.sh    # 동작 검증 (분산 · 세션 복제 · 클러스터 · VIP)
    ├── web_was_ha_rollback.sh  # manifest 기준 원복
    └── templates/
        ├── sample-app/         # 컨테이너별 샘플 앱 (/svcN/, /svcN/api/info.jsp)
        └── web/index.html      # Vue.js 2 HA 확인 화면 (/)
```

## 사용법

### 1. 사이트 값 지정 (IP는 환경변수로)

값은 아래 우선순위로 정해진다.

1. 셸 환경변수
2. `config/ha/web_was_ha.local.env`
3. `web_was_ha.env`의 기본값

IP는 1번 또는 2번 방법으로 넣는다.

```bash
# 방법 A: 환경변수 (sudo 는 환경변수를 지우므로 -E 필요)
export VM1_IP=10.10.1.11 VM2_IP=10.10.1.12 VM3_IP=10.10.1.13
export WEB_VIP=10.10.1.10          # 선택 - 비우면 keepalived 미구성
sudo -E ./init.sh apply -y

# 방법 B: 파일 (3대 모두 같은 내용)
cp config/ha/web_was_ha.local.env.template config/ha/web_was_ha.local.env
vi config/ha/web_was_ha.local.env  # VMn_HOSTNAME, VMn_IP, WEB_VIP, 서비스명(WAS_INSTANCES)
```

현재 서버가 몇 번 노드인지는 `hostname -s`가 `VMn_HOSTNAME`과 같은지로 찾는다.
같은 값이 없으면 서버에 붙은 IP가 `VMn_IP`와 같은지로 찾는다.

### 2. 호스트 env 준비 (VM마다)

```bash
cp config/os_env/hawebwas01.env.template config/os_env/$(hostname -s).env   # VM2/VM3 은 02/03
vi config/os_env/$(hostname -s).env   # HOST_INITIAL_PASSWORD 등
# 호스트명이 hawebwas0N 이 아니면 config/env/, sw_mapping_linux.txt 의 호스트명도 맞출 것
```

### 3. 적용 → 검증 (3대 모두)

```bash
sudo -E ./init.sh apply -y     # VM1, VM2, VM3 각각 실행
sudo -E ./init.sh verify       # 3대 모두 적용한 뒤 아무 노드에서나
```

HA 단계만 다시 적용하거나 검증하려면 다음을 실행한다.

```bash
sudo -E ./ha/web_was_ha_apply.sh -y
sudo -E ./ha/web_was_ha_verify.sh
sudo ./ha/web_was_ha_rollback.sh -y
```

### 4. 동작 확인 샘플 페이지

| 주소 | 내용 |
|---|---|
| `http://<VIP 또는 노드IP>/` | **Vue.js 2 HA 확인 화면**: 응답한 WEB 노드, 서비스별 응답 VM 분포, 세션 카운터 연속 여부 |
| `/svc1/` ~ `/svc5/` | 컨테이너별 샘플 페이지 (응답 노드 · 세션 ID · 카운터) |
| `/svcN/api/info.jsp` | JSON (응답 VM, 컨테이너, 포트, 세션 카운터) |
| `/ha-web-node` | 응답한 nginx 노드 (VIP 전환 확인용) |

**정상 기준**
- 서비스별 9회 호출 시 VM1, VM2, VM3가 고르게 응답한다(분산).
- 세션 카운터가 1→9로 끊김 없이 이어진다(세션 복제).
- WAS 1대를 내려도(`systemctl stop tomcat-ha@c1`) 나머지 2대가 계속 응답하고, 카운터도 이어진다.
- VIP를 쓰는 경우 MASTER의 nginx를 내리면 `/ha-web-node` 응답 노드가 바뀐다.

실제 서비스를 배포하면 `webapps/<서비스명>/`에 앱이 있으므로 샘플은 배포하지 않는다.
샘플을 건너뛰는 기준은 `.os-setup-sample` 표시 파일이 없는 경우다.

## 서비스 운영 명령

```bash
systemctl status tomcat-ha@c1          # 컨테이너별 (c1 ~ c5)
systemctl restart tomcat-ha@c3
systemctl reload nginx-ha              # nginx 설정 반영
systemctl status keepalived            # VIP 사용 시
tail -f /app/was/instances/c1/logs/catalina.out
```

실제 서비스 배포 방법:

1. `/app/was/instances/cN/webapps/<서비스명>.war`(또는 디렉터리)로 둔다.
2. `systemctl restart tomcat-ha@cN`을 실행한다.

세션 복제를 쓰려면 앱 쪽에도 두 가지가 필요하다.

- `WEB-INF/web.xml`에 `<distributable/>`를 넣는다.
- 세션에 넣는 객체는 `Serializable`이어야 한다.

## 포트

| 용도 | 포트 | 비고 |
|---|---|---|
| WEB | 80 (`WEB_LISTEN_PORT`) | nginx master=root, worker=webadm |
| WAS HTTP | 8081 ~ 8085 | nginx → tomcat (AJP 미사용) |
| WAS SHUTDOWN | 8101 ~ 8105 | localhost 전용 |
| 세션 복제 | 4101 ~ 4105 | VM 간 TCP |
| VRRP | IP 프로토콜 112 | keepalived 사용 시 |

firewalld가 켜져 있으면 `web_was_ha_apply.sh`가 필요한 포트를 열고, 롤백 시 닫는다.
VM 사이의 네트워크 ACL이나 보안그룹은 별도로 열어야 한다(8081~8085, 4101~4105, VRRP).

## Oracle 19c Client: 설치형 / 복제형

`sw_mapping_linux.txt`에 둘 중 하나만 적는다. 둘 다 `/oracle`에 설치되기 때문이다.

- `oracle_client_19.3.0.0` → `install_oracle.sh`: runInstaller로 설치하는 방식
- `oracle_clone_19.3.0.0` → `install_oracle2.sh`: 정상 설치된 서버의 `/oracle`을 tar로 받아 복제하는 방식

## 설계 메모

- **세션 복제 동기 방식**: `WAS_CLUSTER_SEND_OPTIONS=6`은 응답하기 전에 다른 노드로 복제를 끝낸다.
  sticky 세션 없이 라운드로빈으로 분산해도 카운터가 끊기지 않는 이유다.
  응답 속도가 더 중요한 서비스는 `8`(비동기)로 바꿀 수 있다. 다만 이 경우 바로 다음 요청이 다른 노드로 가면 직전 변경분이 아직 반영되지 않았을 수 있다.
- **컨테이너 기동 순서**: 먼저 떠 있는 노드에서 세션 상태를 받아오느라 최대 60초까지 기동이 늦어질 수 있다(DeltaManager 상태 전송). 정상 동작이다.
- **Tomcat 버전**: JDK 1.8과 쓰려면 9.0.x(9.0.17 이상, StaticMembershipService 필요)를 쓴다. 10.1 이상은 Java 11 이상이 필요하다.
- **롤백**: `ha/web_was_ha_rollback.sh`는 `tmp/<hostname>/ha_*.txt`에 기록된 것만 되돌린다. 대상은 생성한 파일, 원본을 백업한 파일, 생성한 디렉터리, 등록한 서비스, 연 방화벽 포트다.
  설치한 바이너리(nginx, tomcat, keepalived)는 지우지 않는다.

## 검증 현황

이 샌드박스(Ubuntu 24.04)에서 VM1~3을 루프백 IP 3개(127.0.0.11~13)로 흉내 내어 실제로 실행해 확인했다.

- `web_was_ha_apply.sh`가 3개 노드 모두 정상 종료했고, nginx 설정 문법 검사를 통과했다.
- 컨테이너 c1, c2를 노드당 1개씩 총 6개 띄웠고, 클러스터 멤버를 서로 인식했다("Replication member added" 2건씩).
- nginx를 통해 호출하자 VM1→VM2→VM3 순서로 분산됐고, 세션 카운터가 1→9로 이어졌다.
- VM2의 c1을 강제 종료(kill -9)해도 오류 없이 VM1·VM3로 계속 응답했다. 다시 띄우자 클러스터에 재합류해 기존 세션을 이어받았다(카운터 11).
- `web_was_ha_verify.sh`의 판정과 Vue 확인 화면이 정상 동작했다.
- `web_was_ha_rollback.sh`가 생성물과 서비스 등록을 모두 원복했다.

다음 항목은 실서버에서 먼저 1회 확인할 것을 권장한다.

- 샌드박스에서는 Tomcat 9 tar와 JDK 1.8.0_212를 받을 수 없었다. 그래서 같은 클러스터 클래스를 쓰는 Tomcat 10.1과 OpenJDK 21로 확인했다. **실서버 JDK 1.8.0_212 + Tomcat 9에서 1회 확인이 필요하다.**
- systemd 유닛(`tomcat-ha@`, `nginx-ha`)과 keepalived(VIP), firewalld는 샌드박스에 systemd가 없어 동작하는지 실행해 보지 못했다. 설정 파일 생성까지만 확인했다.
- 파일서버에 `tomcat_<버전>/apache-tomcat-*.tar.gz`와 `vue_<버전>/vue.min.js`를 올려 두어야 한다.
