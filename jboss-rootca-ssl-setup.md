# JBoss EAP 7.4 Root CA / SSL 인증서 이전 가이드 (Windows → RHEL 9.2)

Windows 서버에서 사용하던 Root CA 및 서버 SSL 인증서를 RHEL 9.2 + JBoss EAP 7.4 환경으로 이전하는 절차.

## 목차

1. [사전 판단: 재사용 vs 재발급](#1-사전-판단-재사용-vs-재발급)
2. [Windows에서 인증서 내보내기](#2-windows에서-인증서-내보내기)
3. [RHEL 9.2 시스템 Trust Store에 Root CA 등록](#3-rhel-92-시스템-trust-store에-root-ca-등록)
4. [Java(cacerts)에 Root CA 등록](#4-javacacerts에-root-ca-등록)
5. [서버 인증서 파일 배치](#5-서버-인증서-파일-배치)
6. [Elytron key-store / SSL 설정](#6-elytron-key-store--ssl-설정)
7. [(선택) Elytron trust-store 설정](#7-선택-elytron-trust-store-설정)
8. [방화벽 / SELinux](#8-방화벽--selinux)
9. [검증](#9-검증)
10. [롤백](#10-롤백)

---

## 변수

문서 전체에서 아래 값을 환경에 맞게 바꿔서 사용한다.

| 변수 | 예시 | 설명 |
|---|---|---|
| `JBOSS_HOME` | `/opt/jboss-eap-7.4` | JBoss 설치 경로 |
| `JBOSS_USER` | `jboss` | JBoss 실행 계정 |
| `CONFIG_DIR` | `$JBOSS_HOME/standalone/configuration` | 설정 디렉터리 |
| `ROOTCA_FILE` | `rootca.crt` | Root CA 인증서 (PEM) |
| `SERVER_PFX` | `server.pfx` | 서버 인증서 + 개인키 (PKCS12) |
| `PFX_PASS` | `********` | pfx 비밀번호 |
| `HOSTNAME` | `was.example.com` | 서버 도메인 |

---

## 1. 사전 판단: 재사용 vs 재발급

| 대상 | 재사용 가능 조건 | 재발급 필요 |
|---|---|---|
| **Root CA 인증서** | 항상 가능 (공개키만 포함) | CA 자체가 만료/교체된 경우만 |
| **서버 SSL 인증서** | 도메인(CN/SAN) 동일 + 유효기간 남음 + 개인키 내보내기 가능 | 도메인/IP 변경, 개인키 내보내기 불가, 만료 임박 |

> 중간(Intermediate) CA가 있는 경우 Root CA와 함께 체인 전체를 이전한다.

---

## 2. Windows에서 인증서 내보내기

### 2-1. Root CA (.cer, Base-64)

1. `Win + R` → `certlm.msc`
2. **신뢰할 수 있는 루트 인증 기관 → 인증서** → 대상 CA 우클릭
3. **모든 작업 → 내보내기**
4. 형식: **Base-64 인코딩 X.509 (.CER)** 선택 → `rootca.cer`로 저장

중간 CA가 있으면 **중간 인증 기관 → 인증서**에서 동일하게 내보낸다.

### 2-2. 서버 인증서 (.pfx, 개인키 포함)

1. `certlm.msc` → **개인 → 인증서** → 서버 인증서 우클릭
2. **모든 작업 → 내보내기**
3. **예, 개인 키를 내보냅니다** 선택
   - 이 옵션이 비활성화되어 있으면 개인키 내보내기 불가 → **재발급 필요**
4. 형식: **PKCS #12 (.PFX)**
   - [x] 가능하면 인증 경로에 있는 인증서 모두 포함
5. 비밀번호 설정 → `server.pfx`로 저장

> PowerShell로 내보내기 (선택):
> ```powershell
> $pwd = ConvertTo-SecureString -String "PFX_PASS" -Force -AsPlainText
> Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -like "*was.example.com*" } |
>   Export-PfxCertificate -FilePath C:\temp\server.pfx -Password $pwd -ChainOption BuildChain
> ```

### 2-3. RHEL 서버로 전송

```bash
scp rootca.cer server.pfx user@rhel-server:/tmp/
```

---

## 3. RHEL 9.2 시스템 Trust Store에 Root CA 등록

```bash
# Windows에서 받은 파일의 CRLF 제거 (필요 시)
sed -i 's/\r$//' /tmp/rootca.cer

# PEM 형식 확인 (-----BEGIN CERTIFICATE----- 로 시작해야 함)
head -1 /tmp/rootca.cer

# DER 형식이라면 PEM으로 변환
# openssl x509 -inform der -in /tmp/rootca.cer -out /tmp/rootca.crt

# 등록
sudo cp /tmp/rootca.cer /etc/pki/ca-trust/source/anchors/rootca.crt
sudo update-ca-trust extract

# 확인
trust list | grep -i -A2 "<CA 이름 일부>"
```

---

## 4. Java(cacerts)에 Root CA 등록

JBoss가 사용하는 JDK를 먼저 확인한다.

```bash
grep -E "JAVA_HOME|JAVA=" $JBOSS_HOME/bin/standalone.conf
readlink -f $(which java)
```

### 4-1. RHEL 패키지 OpenJDK (dnf 설치)

`$JAVA_HOME/lib/security/cacerts` → `/etc/pki/java/cacerts` 심볼릭 링크로 연결되어 있어 **3번 작업으로 자동 반영**된다.

```bash
ls -l $(dirname $(dirname $(readlink -f $(which java))))/lib/security/cacerts
keytool -list -cacerts -storepass changeit | grep -i rootca
```

### 4-2. 별도 설치 JDK (tar.gz 등)

```bash
# JDK 11+
keytool -importcert -noprompt -alias rootca \
  -file /tmp/rootca.cer \
  -cacerts -storepass changeit

# JDK 8
keytool -importcert -noprompt -alias rootca \
  -file /tmp/rootca.cer \
  -keystore $JAVA_HOME/jre/lib/security/cacerts -storepass changeit
```

---

## 5. 서버 인증서 파일 배치

```bash
sudo cp /tmp/server.pfx $CONFIG_DIR/server.pfx
sudo chown $JBOSS_USER:$JBOSS_USER $CONFIG_DIR/server.pfx
sudo chmod 600 $CONFIG_DIR/server.pfx

# pfx 내용 확인 (개인키 + 인증서 + 체인 포함 여부)
keytool -list -v -storetype PKCS12 -keystore $CONFIG_DIR/server.pfx -storepass "$PFX_PASS" | \
  grep -E "Alias|Entry type|Owner|Issuer|Valid"
```

`Entry type: PrivateKeyEntry`가 있어야 한다.

---

## 6. Elytron key-store / SSL 설정

JBoss EAP 7.4 기본 설정은 https-listener가 레거시 `security-realm=ApplicationRealm`을 사용한다.
이를 Elytron `ssl-context`로 교체한다.

```bash
$JBOSS_HOME/bin/jboss-cli.sh --connect
```

### 6-1. 설정 백업

```
:take-snapshot
```

### 6-2. key-store → key-manager → server-ssl-context

```
# 1) key-store: pfx(PKCS12)를 그대로 사용
/subsystem=elytron/key-store=httpsKS:add( \
    path=server.pfx, \
    relative-to=jboss.server.config.dir, \
    type=PKCS12, \
    credential-reference={clear-text="PFX_PASS"})

# 2) key-manager
/subsystem=elytron/key-manager=httpsKM:add( \
    key-store=httpsKS, \
    credential-reference={clear-text="PFX_PASS"})

# 3) server-ssl-context
/subsystem=elytron/server-ssl-context=httpsSSC:add( \
    key-manager=httpsKM, \
    protocols=["TLSv1.2"])
```

> pfx에 인증서가 여러 개 있으면 key-manager에 `alias-filter="<alias>"`를 추가한다.

### 6-3. https-listener에 적용

```
batch
/subsystem=undertow/server=default-server/https-listener=https:undefine-attribute(name=security-realm)
/subsystem=undertow/server=default-server/https-listener=https:write-attribute(name=ssl-context, value=httpsSSC)
run-batch

reload
```

### 6-4. (권장) 평문 비밀번호 대신 Credential Store 사용

```
/subsystem=elytron/credential-store=credStore:add( \
    path=credstore.cs, \
    relative-to=jboss.server.config.dir, \
    credential-reference={clear-text="STORE_PASS"}, \
    create=true)

/subsystem=elytron/credential-store=credStore:add-alias(alias=pfxPass, secret-value="PFX_PASS")

/subsystem=elytron/key-store=httpsKS:write-attribute( \
    name=credential-reference, value={store=credStore, alias=pfxPass})
/subsystem=elytron/key-manager=httpsKM:write-attribute( \
    name=credential-reference, value={store=credStore, alias=pfxPass})

reload
```

### 6-5. 적용 결과 (standalone.xml)

```xml
<subsystem xmlns="urn:wildfly:elytron:12.0" ...>
    <tls>
        <key-stores>
            <key-store name="httpsKS">
                <credential-reference clear-text="PFX_PASS"/>
                <implementation type="PKCS12"/>
                <file path="server.pfx" relative-to="jboss.server.config.dir"/>
            </key-store>
        </key-stores>
        <key-managers>
            <key-manager name="httpsKM" key-store="httpsKS">
                <credential-reference clear-text="PFX_PASS"/>
            </key-manager>
        </key-managers>
        <server-ssl-contexts>
            <server-ssl-context name="httpsSSC" protocols="TLSv1.2" key-manager="httpsKM"/>
        </server-ssl-contexts>
    </tls>
</subsystem>

<subsystem xmlns="urn:jboss:domain:undertow:12.0" ...>
    <server name="default-server">
        <https-listener name="https" socket-binding="https" ssl-context="httpsSSC" enable-http2="true"/>
    </server>
</subsystem>
```

> **Domain 모드**: 명령 앞에 `/profile=<프로파일명>`을 붙인다.
> 예) `/profile=full/subsystem=elytron/key-store=httpsKS:add(...)`

---

## 7. (선택) Elytron trust-store 설정

다음 경우에만 필요하다.

- 클라이언트 인증서 검증(mTLS)
- JBoss에서 외부로 나가는 HTTPS 호출에 JVM 기본 cacerts 대신 별도 trust store를 쓰고 싶을 때

### 7-1. Root CA로 trust store 생성

```bash
keytool -importcert -noprompt -alias rootca \
  -file /tmp/rootca.cer \
  -keystore $CONFIG_DIR/rootca-truststore.p12 \
  -storetype PKCS12 -storepass "TRUST_PASS"

sudo chown $JBOSS_USER:$JBOSS_USER $CONFIG_DIR/rootca-truststore.p12
sudo chmod 600 $CONFIG_DIR/rootca-truststore.p12
```

### 7-2. Elytron 등록

```
/subsystem=elytron/key-store=caTS:add( \
    path=rootca-truststore.p12, \
    relative-to=jboss.server.config.dir, \
    type=PKCS12, \
    credential-reference={clear-text="TRUST_PASS"})

/subsystem=elytron/trust-manager=caTM:add(key-store=caTS)
```

### 7-3-A. mTLS (클라이언트 인증서 검증)

```
/subsystem=elytron/server-ssl-context=httpsSSC:write-attribute(name=trust-manager, value=caTM)
/subsystem=elytron/server-ssl-context=httpsSSC:write-attribute(name=want-client-auth, value=true)
# 필수로 강제하려면 want 대신 need-client-auth=true
reload
```

### 7-3-B. 아웃바운드 HTTPS 기본 컨텍스트

```
/subsystem=elytron/client-ssl-context=outboundSSC:add(trust-manager=caTM, protocols=["TLSv1.2"])
/subsystem=elytron:write-attribute(name=default-ssl-context, value=outboundSSC)
reload
```

> `default-ssl-context`를 지정하면 JVM 전체 기본 SSLContext가 바뀐다. 다른 외부 연동(공인 인증서 사이트 등)이 있다면 해당 CA도 trust store에 포함되어 있는지 확인할 것.

---

## 8. 방화벽 / SELinux

```bash
# 포트 확인 (기본 8443)
/subsystem=socket-binding-group=standard-sockets/socket-binding=https:read-attribute(name=port)

# 방화벽 오픈
sudo firewall-cmd --permanent --add-port=8443/tcp
sudo firewall-cmd --reload

# SELinux 컨텍스트 복원 (파일을 /tmp에서 cp 했을 때)
sudo restorecon -Rv $CONFIG_DIR
```

---

## 9. 검증

```bash
# 1) 서버 로그 확인
grep -iE "ssl|https|elytron|8443" $JBOSS_HOME/standalone/log/server.log | tail -20

# 2) 인증서 체인 확인
openssl s_client -connect $HOSTNAME:8443 -servername $HOSTNAME -showcerts </dev/null 2>/dev/null | \
  grep -E "s:|i:|Verify return code"

# 3) Root CA 기준 검증 (Verify return code: 0 (ok) 이어야 함)
openssl s_client -connect $HOSTNAME:8443 -servername $HOSTNAME \
  -CAfile /etc/pki/ca-trust/source/anchors/rootca.crt </dev/null 2>/dev/null | grep "Verify return code"

# 4) curl (시스템 trust store 사용)
curl -v https://$HOSTNAME:8443/ 2>&1 | grep -E "SSL|subject|issuer|expire"

# 5) Elytron 설정 확인
$JBOSS_HOME/bin/jboss-cli.sh --connect \
  --command="/subsystem=elytron/key-store=httpsKS:read-aliases"
```

### 자주 나오는 오류

| 증상 | 원인 / 조치 |
|---|---|
| `keystore password was incorrect` | `credential-reference` 비밀번호 확인 |
| `Entry type: trustedCertEntry` 만 존재 | 개인키 없이 내보낸 것 → pfx 다시 내보내기 |
| `unable to get local issuer certificate` | 중간 CA 누락 → pfx 내보낼 때 체인 포함, 또는 중간 CA도 trust 등록 |
| `WFLYCTL0105` / security-realm 충돌 | 6-3의 `undefine-attribute(name=security-realm)` 먼저 실행 |
| 8443 접속 불가 | 방화벽, `jboss.bind.address` 확인 (`-b 0.0.0.0`) |
| `Permission denied` (파일) | 소유자/권한, `restorecon` 확인 |

---

## 10. 롤백

```bash
# 6-1에서 생성한 스냅샷으로 복구
ls $JBOSS_HOME/standalone/configuration/standalone_xml_history/snapshot/

# JBoss 중지 후
cp $JBOSS_HOME/standalone/configuration/standalone_xml_history/snapshot/<스냅샷파일>.xml \
   $JBOSS_HOME/standalone/configuration/standalone.xml
```

시스템 trust store에서 Root CA 제거:

```bash
sudo rm /etc/pki/ca-trust/source/anchors/rootca.crt
sudo update-ca-trust extract
```

---

## 보안 주의

- `server.pfx`, `*.p12`, `credstore.cs`, 비밀번호는 **절대 git에 커밋하지 않는다.**
- `.gitignore` 예시:
  ```
  *.pfx
  *.p12
  *.jks
  *.cs
  *.key
  ```
