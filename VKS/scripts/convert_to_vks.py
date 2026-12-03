#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
convert_to_vks.py
  export_resources.sh 로 추출한 OpenShift 매니페스트를
  VKS(VMware vSphere Kubernetes Service)용 표준 Kubernetes 매니페스트로 1차 자동 변환한다.

  - Route            → Ingress (networking.k8s.io/v1)
  - DeploymentConfig → Deployment (apps/v1)
  - ImageStream / ImageStreamTag / BuildConfig / Template → 제외 (리포트 기록)
  - openshift.io 계열 어노테이션 제거
  - 이미지 레지스트리 경로 치환 (OpenShift 내부 레지스트리 → Harbor)
  - Route host 도메인 치환, StorageClass 치환
  - Pod 템플릿에 PSA restricted 대응 기본 securityContext 보강, imagePullSecrets 추가
  - 제거된 API 버전 갱신 (batch/v1beta1 CronJob → batch/v1 등)
  - 자동 처리 불가 항목은 CONVERSION_REPORT.md 에 [확인 필요]로 기록

사용법:
  python3 convert_to_vks.py <input_dir> <output_dir> [옵션]

  --registry-map  "SRC=DST"        이미지 경로 접두사 치환 (여러 번 지정 가능)
                                   예) image-registry.openshift-image-registry.svc:5000/app-ns=harbor.ds.example/app
  --host-suffix-map "SRC=DST"      Route host 접미사 치환 (여러 번 지정 가능)
                                   예) .apps.sds.example=.ds.example
  --ingress-class NAME             Ingress spec.ingressClassName
  --storageclass-map "SRC=DST"     PVC StorageClass 치환 (여러 번 지정 가능)
  --image-pull-secret NAME         Pod 템플릿에 imagePullSecrets 추가
  --no-security-context            securityContext 자동 보강 안 함

요구: python3, PyYAML
"""
import argparse
import copy
import os
import sys

try:
    import yaml
except ImportError:
    sys.exit("[ERROR] PyYAML 필요: dnf install python3-pyyaml / apt-get install python3-yaml / pip3 install pyyaml")


# ---------------------------------------------------------------- 공통 유틸
class Report:
    def __init__(self):
        self.converted = []   # (src, dst, note)
        self.skipped = []     # (src, reason)
        self.todo = []        # (resource, message)

    def conv(self, src, dst, note=""):
        self.converted.append((src, dst, note))

    def skip(self, src, reason):
        self.skipped.append((src, reason))

    def need(self, res, msg):
        self.todo.append((res, msg))

    def write(self, path):
        with open(path, "w", encoding="utf-8") as f:
            f.write("# 변환 리포트 (OpenShift → VKS)\n\n")
            f.write("> `convert_to_vks.py` 자동 생성. **[확인 필요]** 항목은 `07-리소스-변환-가이드.md`를 참고해 수작업 보정한다.\n\n")
            f.write(f"## 1. [확인 필요] 항목 ({len(self.todo)}건)\n\n")
            if self.todo:
                f.write("| # | 리소스 | 내용 | 처리 |\n|---|---|---|---|\n")
                for i, (r, m) in enumerate(self.todo, 1):
                    f.write(f"| {i} | `{r}` | {m} | ⬜ |\n")
            else:
                f.write("없음\n")
            f.write(f"\n## 2. 변환·복사된 리소스 ({len(self.converted)}건)\n\n")
            f.write("| 원본 | 결과 | 비고 |\n|---|---|---|\n")
            for s, d, n in self.converted:
                f.write(f"| `{s}` | `{d}` | {n} |\n")
            f.write(f"\n## 3. 제외된 리소스 ({len(self.skipped)}건)\n\n")
            if self.skipped:
                f.write("| 원본 | 사유 |\n|---|---|\n")
                for s, r in self.skipped:
                    f.write(f"| `{s}` | {r} |\n")
            else:
                f.write("없음\n")


def parse_map(items):
    m = []
    for it in items or []:
        if "=" not in it:
            sys.exit(f"[ERROR] 매핑 형식 오류(SRC=DST): {it}")
        s, d = it.split("=", 1)
        m.append((s, d))
    return m


def load_docs(path):
    with open(path, encoding="utf-8") as f:
        if path.endswith(".json"):
            import json
            docs = [json.load(f)]
        else:
            docs = [d for d in yaml.safe_load_all(f) if d]
    out = []
    for d in docs:
        if d.get("kind") == "List" or (d.get("kind", "").endswith("List") and "items" in d):
            out.extend(d.get("items") or [])
        else:
            out.append(d)
    return out


def rid(obj):
    return f"{obj.get('kind')}/{(obj.get('metadata') or {}).get('name')}"


DROP_ANNOTATION_PREFIXES = (
    "openshift.io/",
    "image.openshift.io/",
    "app.openshift.io/",
    "template.openshift.io/",
    "kubectl.kubernetes.io/last-applied-configuration",
    "deployment.kubernetes.io/revision",
)
FLAG_ANNOTATIONS = {
    "service.beta.openshift.io/serving-cert-secret-name":
        "OpenShift Service CA 인증서 자동 발급 사용 → VKS에는 없음. cert-manager 또는 수동 인증서 Secret 필요",
    "service.alpha.openshift.io/serving-cert-secret-name":
        "OpenShift Service CA 인증서 자동 발급 사용 → VKS에는 없음. cert-manager 또는 수동 인증서 Secret 필요",
    "service.beta.openshift.io/inject-cabundle":
        "OpenShift CA 번들 자동 주입 사용 → VKS에는 없음. CA 번들 ConfigMap 수동 생성 필요",
}
DROP_LABEL_PREFIXES = ("openshift.io/", "app.openshift.io/", "template.openshift.io/")


def clean_meta(meta, res, rpt, is_template=False):  # noqa: ARG001
    if not meta:
        return
    ann = meta.get("annotations") or {}
    for k in list(ann):
        if k in FLAG_ANNOTATIONS:
            rpt.need(res, f"어노테이션 `{k}`: {FLAG_ANNOTATIONS[k]}")
            del ann[k]
        elif k.startswith(DROP_ANNOTATION_PREFIXES) or ".openshift.io/" in k:
            del ann[k]
    if ann:
        meta["annotations"] = ann
    else:
        meta.pop("annotations", None)
    lab = meta.get("labels") or {}
    for k in list(lab):
        # deploymentconfig=<name> 라벨은 Service selector가 참조하는 경우가 많아 유지한다
        if k.startswith(DROP_LABEL_PREFIXES) or k == "openshift.io/deployment-config.name":
            del lab[k]
    if lab:
        meta["labels"] = lab
    else:
        meta.pop("labels", None)
    for k in ("namespace", "uid", "resourceVersion", "creationTimestamp", "generation", "managedFields", "selfLink"):
        meta.pop(k, None)


def map_image(img, regmap):
    for s, d in regmap:
        if img.startswith(s):
            return d + img[len(s):], True
    return img, False


# ---------------------------------------------------------------- Pod 템플릿
def fix_pod_spec(spec, res, args, rpt, regmap):
    if spec is None:
        return
    containers = (spec.get("initContainers") or []) + (spec.get("containers") or [])
    for c in containers:
        img = c.get("image") or ""
        if not img or img == " ":
            rpt.need(res, f"컨테이너 `{c.get('name')}` 이미지가 비어 있음(ImageStream trigger로 주입되던 방식) → Harbor 이미지 경로 직접 지정")
        else:
            new, hit = map_image(img, regmap)
            c["image"] = new
            if not hit and ("openshift-image-registry" in img or "image-registry.openshift" in img):
                rpt.need(res, f"컨테이너 `{c.get('name')}` 이미지가 OpenShift 내부 레지스트리 경로인데 --registry-map에 해당 없음: `{img}`")
            if "@sha256:" not in new and new.endswith(":latest"):
                rpt.need(res, f"컨테이너 `{c.get('name')}` 이미지 `latest` 태그 → digest 또는 고정 태그 권장")
        if not args.no_security_context:
            sc = c.setdefault("securityContext", {})
            if sc.get("privileged"):
                rpt.need(res, f"컨테이너 `{c.get('name')}` privileged=true → PSA restricted/baseline 불가, 설계 재검토 필요")
            sc.setdefault("allowPrivilegeEscalation", False)
            caps = sc.setdefault("capabilities", {})
            if caps.get("add"):
                rpt.need(res, f"컨테이너 `{c.get('name')}` capabilities.add={caps.get('add')} → restricted는 NET_BIND_SERVICE 외 불가")
            caps.setdefault("drop", ["ALL"])
            if sc.get("runAsUser") == 0:
                rpt.need(res, f"컨테이너 `{c.get('name')}` runAsUser=0(root) → restricted 위반")

    if not args.no_security_context:
        psc = spec.setdefault("securityContext", {})
        psc.setdefault("runAsNonRoot", True)
        psc.setdefault("seccompProfile", {"type": "RuntimeDefault"})
        if "runAsUser" not in psc and not any((c.get("securityContext") or {}).get("runAsUser") for c in containers):
            rpt.need(res, "runAsUser 미지정 — OpenShift는 임의 UID로 실행했지만 VKS는 이미지 USER로 실행. "
                          "이미지 USER가 root/이름(비숫자)이면 기동 실패 → `runAsUser`(숫자) 지정 또는 이미지 수정")
        if "fsGroup" not in psc and spec.get("volumes") and any("persistentVolumeClaim" in v for v in spec["volumes"]):
            rpt.need(res, "PVC 사용 중인데 fsGroup 미지정 → 볼륨 쓰기 권한 확보를 위해 `fsGroup` 지정 권장")

    if args.image_pull_secret:
        ips = spec.setdefault("imagePullSecrets", [])
        if not any(s.get("name") == args.image_pull_secret for s in ips):
            ips.append({"name": args.image_pull_secret})
    # OpenShift 자동 생성 dockercfg 시크릿 참조 제거
    if spec.get("imagePullSecrets"):
        spec["imagePullSecrets"] = [s for s in spec["imagePullSecrets"]
                                    if "-dockercfg-" not in (s.get("name") or "")]
        if not spec["imagePullSecrets"]:
            spec.pop("imagePullSecrets")

    ns = spec.get("nodeSelector") or {}
    for k in list(ns):
        if k.startswith("node-role.kubernetes.io/") or "openshift" in k:
            rpt.need(res, f"nodeSelector `{k}` 제거됨 (OpenShift 노드 역할 라벨) → VKS 노드풀 라벨로 재지정 필요 시 추가")
            del ns[k]
        else:
            rpt.need(res, f"nodeSelector `{k}={ns[k]}` → VKS 노드에 동일 라벨 존재 여부 확인")
    if "nodeSelector" in spec and not ns:
        spec.pop("nodeSelector")
    if spec.get("tolerations"):
        rpt.need(res, "tolerations 존재 → VKS 노드 taint 기준으로 재검토")
    for k in ("serviceAccount",):   # deprecated 필드 정리
        if k in spec and "serviceAccountName" not in spec:
            spec["serviceAccountName"] = spec[k]
        spec.pop(k, None)
    if spec.get("serviceAccountName") in ("deployer", "builder"):
        spec.pop("serviceAccountName")
    spec.pop("dnsPolicy", None) if spec.get("dnsPolicy") == "ClusterFirst" else None
    spec.pop("schedulerName", None) if spec.get("schedulerName") == "default-scheduler" else None
    for v in spec.get("volumes") or []:
        if "secret" in v and "-dockercfg-" in (v["secret"].get("secretName") or ""):
            rpt.need(res, f"볼륨 `{v.get('name')}`이 OpenShift 자동 생성 dockercfg Secret 참조 → 제거 또는 대체")


def pod_template_spec(obj):
    k = obj.get("kind")
    spec = obj.get("spec") or {}
    if k in ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "DeploymentConfig"):
        return spec.get("template", {}).get("spec"), spec.get("template", {}).get("metadata")
    if k == "CronJob":
        t = spec.get("jobTemplate", {}).get("spec", {}).get("template", {})
        return t.get("spec"), t.get("metadata")
    if k == "Pod":
        return spec, None
    return None, None


# ---------------------------------------------------------------- 리소스별 변환
def convert_dc(dc, args, rpt):
    res = rid(dc)
    spec = dc.get("spec") or {}
    out = {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": copy.deepcopy(dc.get("metadata") or {})}
    dspec = {}
    if "replicas" in spec:
        dspec["replicas"] = spec["replicas"]
    if "revisionHistoryLimit" in spec:
        dspec["revisionHistoryLimit"] = spec["revisionHistoryLimit"]
    if "minReadySeconds" in spec:
        dspec["minReadySeconds"] = spec["minReadySeconds"]

    # DC selector(map) → Deployment selector.matchLabels. deploymentconfig=<name> 라벨도 그대로 유지
    # (Service selector가 이 라벨을 참조하는 경우가 많으므로 제거하지 않는다)
    sel = dict(spec.get("selector") or {})
    tmpl = copy.deepcopy(spec.get("template") or {})
    tlabels = (tmpl.get("metadata") or {}).get("labels") or {}
    if not sel:
        sel = dict(tlabels) or {"app": dc["metadata"]["name"]}
        rpt.need(res, f"DC selector 없음 → template 라벨로 selector 생성: {sel}")
    dspec["selector"] = {"matchLabels": sel}
    for k, v in sel.items():
        if tlabels.get(k) != v:
            tmpl.setdefault("metadata", {}).setdefault("labels", {})[k] = v

    st = spec.get("strategy") or {}
    if st.get("type") == "Recreate":
        dspec["strategy"] = {"type": "Recreate"}
    else:
        rp = st.get("rollingParams") or {}
        ru = {}
        if "maxSurge" in rp:
            ru["maxSurge"] = rp["maxSurge"]
        if "maxUnavailable" in rp:
            ru["maxUnavailable"] = rp["maxUnavailable"]
        dspec["strategy"] = {"type": "RollingUpdate", **({"rollingUpdate": ru} if ru else {})}
    for hk in ("pre", "mid", "post"):
        if (st.get("rollingParams") or {}).get(hk) or (st.get("recreateParams") or {}).get(hk):
            rpt.need(res, f"DC 배포 훅(lifecycle hook `{hk}`) 사용 → Deployment에는 없음. Job/initContainer로 대체")
    if st.get("type") == "Custom":
        rpt.need(res, "DC Custom 배포 전략 → Deployment 미지원, 수동 설계 필요")
    if spec.get("test"):
        rpt.need(res, "DC `test: true` 설정 → Deployment 미지원")

    # ImageChange 트리거 → 이미지 경로 보정
    containers = {c["name"]: c for c in (tmpl.get("spec") or {}).get("containers") or []}
    for tr in spec.get("triggers") or []:
        if tr.get("type") == "ImageChange":
            p = tr.get("imageChangeParams") or {}
            frm = p.get("from") or {}
            for cname in p.get("containerNames") or []:
                c = containers.get(cname)
                if c is not None:
                    last = p.get("lastTriggeredImage")
                    if last and (not c.get("image") or c.get("image", "").strip() == ""):
                        c["image"] = last
                    rpt.need(res, f"컨테이너 `{cname}`가 ImageStreamTag `{frm.get('namespace', '')}/{frm.get('name')}` 트리거로 배포되던 구조 "
                                  "→ 이미지 자동 갱신 없음. 현재 배포된 이미지(lastTriggeredImage)로 고정됨 → Harbor 경로·digest 확인, "
                                  "이후 이미지 갱신은 CI/CD에서 처리")
    dspec["template"] = tmpl
    out["spec"] = dspec
    return out


def find_service_port(services, svc_name, target):
    svc = services.get(svc_name)
    if not svc:
        return None
    ports = (svc.get("spec") or {}).get("ports") or []
    if target is None:
        return ports[0].get("port") if len(ports) == 1 else None
    for p in ports:
        if p.get("name") == target or p.get("targetPort") == target or str(p.get("targetPort")) == str(target) \
                or str(p.get("port")) == str(target):
            return p.get("port")
    return None


def map_host(host, hostmap):
    for s, d in hostmap:
        if host.endswith(s):
            return host[: -len(s)] + d, True
    return host, False


def convert_route(rt, args, rpt, services, hostmap, gen_secrets):
    res = rid(rt)
    spec = rt.get("spec") or {}
    name = rt["metadata"]["name"]
    out = {"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": copy.deepcopy(rt.get("metadata") or {})}

    host = spec.get("host")
    if host:
        new_host, hit = map_host(host, hostmap)
        if not hit:
            rpt.need(res, f"host `{host}`가 --host-suffix-map에 해당 없음 → DS 도메인으로 직접 수정")
        host = new_host
    else:
        rpt.need(res, "host 미지정(OpenShift가 자동 생성하던 host) → VKS에는 자동 생성 없음, 서비스 DNS 이름 지정 필요")
        host = f"{name}.CHANGE-ME.example"

    to = spec.get("to") or {}
    svc = to.get("name")
    tport = (spec.get("port") or {}).get("targetPort")
    port_num = find_service_port(services, svc, tport)
    if isinstance(tport, str) and port_num is None:
        backend_port = {"name": tport}
        rpt.need(res, f"Route port.targetPort `{tport}`에 대응하는 Service `{svc}` 포트를 찾지 못해 이름으로 지정 → Service 포트 이름 일치 여부 확인")
    elif port_num is None:
        backend_port = {"number": int(tport) if tport is not None and str(tport).isdigit() else 80}
        rpt.need(res, f"Service `{svc}` 포트 자동 매핑 실패 → backend port 확인 (임시값 {backend_port['number']})")
    else:
        backend_port = {"number": port_num}
    if spec.get("alternateBackends"):
        rpt.need(res, "alternateBackends(가중치 분산) 사용 → 표준 Ingress 미지원. 컨트롤러별 canary/weight 기능으로 대체")
    if to.get("weight") not in (None, 100):
        rpt.need(res, f"backend weight={to.get('weight')} → 표준 Ingress 미지원")
    if spec.get("wildcardPolicy") and spec.get("wildcardPolicy") != "None":
        rpt.need(res, f"wildcardPolicy={spec.get('wildcardPolicy')} → Ingress 와일드카드 host 및 DNS 별도 설계")

    path = spec.get("path") or "/"
    ispec = {}
    if args.ingress_class:
        ispec["ingressClassName"] = args.ingress_class
    else:
        rpt.need(res, "ingressClassName 미지정 → `kubectl get ingressclass` 확인 후 지정 (--ingress-class)")
    ispec["rules"] = [{
        "host": host,
        "http": {"paths": [{
            "path": path,
            "pathType": "Prefix",
            "backend": {"service": {"name": svc, "port": backend_port}},
        }]},
    }]

    tls = spec.get("tls")
    if tls and tls.get("termination") == "passthrough":
        rpt.need(res, "passthrough TLS → 표준 Ingress로 표현 불가하여 **Ingress를 생성하지 않음**. "
                      f"Service `{svc}`를 `type: LoadBalancer`로 노출하거나 컨트롤러의 TLS passthrough 기능"
                      "(Contour HTTPProxy `tls.passthrough: true` 등)으로 수동 작성")
        return None
    if tls:
        term = tls.get("termination")
        secret_name = f"{name}-tls"
        if term == "edge":
            ispec["tls"] = [{"hosts": [host], "secretName": secret_name}]
            if tls.get("certificate") and tls.get("key"):
                gen_secrets.append({
                    "apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/tls",
                    "metadata": {"name": secret_name},
                    "stringData": {"tls.crt": tls["certificate"] + ("\n" + tls["caCertificate"] if tls.get("caCertificate") else ""),
                                   "tls.key": tls["key"]},
                })
                rpt.need(res, f"Route에 포함된 인증서를 TLS Secret `{secret_name}`으로 생성(_secret/ 폴더, Git 제외). "
                              "단, host 도메인이 바뀌면 **새 도메인 인증서로 교체** 필요")
            else:
                rpt.need(res, f"edge TLS(라우터 기본 인증서 사용) → DS 도메인용 인증서로 TLS Secret `{secret_name}` 생성 필요")
        elif term == "reencrypt":
            ispec["tls"] = [{"hosts": [host], "secretName": secret_name}]
            rpt.need(res, "reencrypt TLS → 백엔드 HTTPS 연결 설정이 Ingress 컨트롤러별 어노테이션 필요 "
                          "(예: Contour `projectcontour.io/upstream-protocol.tls`, NGINX `nginx.ingress.kubernetes.io/backend-protocol: HTTPS`). "
                          f"프론트 인증서 Secret `{secret_name}` 생성 필요")
        pol = tls.get("insecureEdgeTerminationPolicy")
        if pol == "Redirect":
            rpt.need(res, "HTTP→HTTPS Redirect 정책 → 컨트롤러별 설정 (대부분 TLS 설정 시 기본 redirect, NGINX는 `ssl-redirect` 어노테이션)")
        elif pol == "Allow":
            rpt.need(res, "HTTP 허용(Allow) 정책 → 컨트롤러가 기본 redirect하면 동작 달라짐, 확인 필요")

    ann = (rt.get("metadata") or {}).get("annotations") or {}
    for k in ann:
        if k.startswith("haproxy.router.openshift.io/") or k.startswith("router.openshift.io/"):
            rpt.need(res, f"라우터 어노테이션 `{k}={ann[k]}` (timeout/sticky/IP 화이트리스트 등) → Ingress 컨트롤러 어노테이션으로 재작성")
    out["spec"] = ispec
    return out


API_UPGRADES = {
    ("batch/v1beta1", "CronJob"): "batch/v1",
    ("policy/v1beta1", "PodDisruptionBudget"): "policy/v1",
    ("autoscaling/v2beta1", "HorizontalPodAutoscaler"): "autoscaling/v2",
    ("autoscaling/v2beta2", "HorizontalPodAutoscaler"): "autoscaling/v2",
    ("authorization.openshift.io/v1", "Role"): "rbac.authorization.k8s.io/v1",
    ("authorization.openshift.io/v1", "RoleBinding"): "rbac.authorization.k8s.io/v1",
    ("route.openshift.io/v1", "Route"): None,
}

SKIP_KINDS = {
    "ImageStream": "OpenShift 전용 — 이미지는 Harbor에서 직접 참조",
    "ImageStreamTag": "OpenShift 전용",
    "ImageTag": "OpenShift 전용",
    "BuildConfig": "OpenShift 전용 — CI/CD 파이프라인에서 빌드 후 Harbor push",
    "Build": "OpenShift 전용",
    "Template": "OpenShift 전용 — Helm/Kustomize 또는 일반 YAML로 대체",
    "ReplicationController": "DC가 생성한 RC — Deployment로 대체",
    "ReplicaSet": "Deployment가 생성 — 이관 불필요",
    "Pod": "컨트롤러가 생성 — 이관 불필요",
    "Event": "이관 불필요",
    "EndpointSlice": "자동 생성",
    "Endpoints": "자동 생성",
}


def convert_obj(obj, args, rpt, services, regmap, hostmap, scmap, gen_secrets):
    kind = obj.get("kind")
    api = obj.get("apiVersion", "")
    res = rid(obj)

    if kind in SKIP_KINDS:
        rpt.skip(res, SKIP_KINDS[kind])
        return None
    if kind == "Secret":
        rpt.skip(res, "Secret은 `_secret/`에서 별도 관리 (Git 커밋 금지)")
        return None

    if kind == "DeploymentConfig":
        new = convert_dc(obj, args, rpt)
        rpt.conv(res, rid(new), "DC → Deployment")
    elif kind == "Route":
        new = convert_route(obj, args, rpt, services, hostmap, gen_secrets)
        if new is None:
            rpt.skip(res, "passthrough Route — 수동 작성 필요 ([확인 필요] 참고)")
            return None
        rpt.conv(res, rid(new), "Route → Ingress")
    else:
        new = copy.deepcopy(obj)
        key = (api, kind)
        if key in API_UPGRADES and API_UPGRADES[key]:
            new["apiVersion"] = API_UPGRADES[key]
            rpt.conv(res, rid(new), f"apiVersion {api} → {API_UPGRADES[key]}")
        elif ".openshift.io" in api:
            rpt.skip(res, f"OpenShift 전용 API `{api}` — 수동 검토")
            rpt.need(res, f"OpenShift 전용 API `{api}` 리소스 제외됨 → 필요 기능인지 확인")
            return None
        elif api.endswith("v1beta1") or api.endswith("v2beta1") or api.endswith("v2beta2"):
            rpt.need(res, f"beta API `{api}` → VKS 버전에서 제거 여부 확인")
            rpt.conv(res, rid(new), "")
        else:
            rpt.conv(res, rid(new), "")

    clean_meta(new.get("metadata"), rid(new), rpt)

    # 종류별 보정
    k = new.get("kind")
    if k == "PersistentVolumeClaim":
        spec = new.setdefault("spec", {})
        sc = spec.get("storageClassName")
        mapped = dict(scmap).get(sc) if sc else None
        if mapped:
            spec["storageClassName"] = mapped
        else:
            rpt.need(rid(new), f"StorageClass `{sc}` 매핑 없음 → --storageclass-map 지정 또는 수동 수정")
        if "ReadWriteMany" in (spec.get("accessModes") or []):
            rpt.need(rid(new), "ReadWriteMany → VKS에서 vSAN File Service 등 RWX 지원 StorageClass 필요")
        spec.pop("volumeName", None)
        spec.pop("volumeMode", None) if spec.get("volumeMode") == "Filesystem" else None
    elif k == "Service":
        spec = new.setdefault("spec", {})
        for f in ("clusterIP", "clusterIPs", "ipFamilies", "ipFamilyPolicy", "internalTrafficPolicy"):
            spec.pop(f, None)
        if spec.get("type") == "NodePort":
            rpt.need(rid(new), "NodePort 서비스 → VKS에서는 Ingress 또는 LoadBalancer 사용 권장")
        if spec.get("type") == "LoadBalancer":
            rpt.need(rid(new), "LoadBalancer 서비스 → DS NSX/Avi에서 VIP 할당, 고정 IP 필요 시 관리자 협의")
        if spec.get("externalIPs"):
            rpt.need(rid(new), "externalIPs 사용 → VKS 정책상 허용 여부 확인")
    elif k in ("RoleBinding", "ClusterRoleBinding"):
        rr = new.get("roleRef") or {}
        if rr.get("name", "").startswith("system:"):
            rpt.need(rid(new), f"roleRef `{rr.get('name')}`은 OpenShift 시스템 롤 → VKS에 없을 수 있음, 필요 권한으로 Role 재작성")
        for s in new.get("subjects") or []:
            if s.get("kind") in ("User", "Group"):
                rpt.need(rid(new), f"subject {s.get('kind')} `{s.get('name')}` → VKS 사용자/그룹(vSphere SSO)으로 재지정")
            s.pop("namespace", None) if s.get("kind") == "ServiceAccount" else None
            if s.get("kind") == "ServiceAccount" and s.get("name") in ("deployer", "builder"):
                rpt.need(rid(new), f"OpenShift 시스템 SA `{s.get('name')}` 대상 바인딩 → 불필요 시 삭제")
        new.pop("userNames", None)
        new.pop("groupNames", None)
    elif k == "Role":
        for r in new.get("rules") or []:
            if any(".openshift.io" in g for g in r.get("apiGroups") or []):
                rpt.need(rid(new), f"Role 규칙에 OpenShift API 그룹 {r.get('apiGroups')} → 제거/대체")
    elif k == "NetworkPolicy":
        s = yaml.safe_dump(new.get("spec") or {})
        if "openshift" in s or "policy-group" in s:
            rpt.need(rid(new), "NetworkPolicy가 OpenShift 네임스페이스/라벨(ingress router 등) 참조 → VKS Ingress 컨트롤러 네임스페이스 기준으로 재작성")
        else:
            rpt.need(rid(new), "NetworkPolicy → VKS CNI(Antrea/Calico) 적용 여부 및 Ingress 컨트롤러 허용 규칙 확인")
    elif k == "ServiceAccount":
        new.pop("secrets", None)
        new.pop("imagePullSecrets", None)
        if args.image_pull_secret:
            new["imagePullSecrets"] = [{"name": args.image_pull_secret}]

    pspec, pmeta = pod_template_spec(new)
    if pspec is not None:
        fix_pod_spec(pspec, rid(new), args, rpt, regmap)
        if pmeta is not None:
            clean_meta(pmeta, rid(new), rpt, is_template=True)
            if pmeta == {}:
                pass
    return new


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser(description="OpenShift 매니페스트 → VKS 표준 Kubernetes 매니페스트 1차 변환")
    ap.add_argument("input_dir")
    ap.add_argument("output_dir")
    ap.add_argument("--registry-map", action="append", default=[])
    ap.add_argument("--host-suffix-map", action="append", default=[])
    ap.add_argument("--ingress-class")
    ap.add_argument("--storageclass-map", action="append", default=[])
    ap.add_argument("--image-pull-secret")
    ap.add_argument("--no-security-context", action="store_true")
    args = ap.parse_args()

    regmap = parse_map(args.registry_map)
    hostmap = parse_map(args.host_suffix_map)
    scmap = parse_map(args.storageclass_map)
    if not regmap:
        print("[WARN] --registry-map 미지정: 이미지 경로가 그대로 유지됩니다.", file=sys.stderr)

    # 입력 로드 (_secret 제외)
    objs = []
    for root, dirs, files in os.walk(args.input_dir):
        dirs[:] = [d for d in dirs if not d.startswith("_")]
        for fn in sorted(files):
            if fn.endswith((".yaml", ".yml", ".json")):
                p = os.path.join(root, fn)
                try:
                    objs.extend(load_docs(p))
                except Exception as e:
                    print(f"[WARN] {p} 읽기 실패: {e}", file=sys.stderr)
    if not objs:
        sys.exit(f"[ERROR] {args.input_dir} 에서 매니페스트를 찾지 못했습니다.")

    services = {o["metadata"]["name"]: o for o in objs if o.get("kind") == "Service"}
    rpt = Report()
    gen_secrets = []
    os.makedirs(args.output_dir, exist_ok=True)
    count = 0
    for o in objs:
        new = convert_obj(o, args, rpt, services, regmap, hostmap, scmap, gen_secrets)
        if not new:
            continue
        d = os.path.join(args.output_dir, new["kind"].lower())
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, f"{new['metadata']['name']}.yaml"), "w", encoding="utf-8") as f:
            yaml.safe_dump(new, f, sort_keys=False, allow_unicode=True, default_flow_style=False)
        count += 1

    if gen_secrets:
        sd = os.path.join(args.output_dir, "_secret")
        os.makedirs(sd, exist_ok=True)
        os.chmod(sd, 0o700)
        with open(os.path.join(sd, ".gitignore"), "w") as f:
            f.write("*\n")
        for s in gen_secrets:
            with open(os.path.join(sd, f"{s['metadata']['name']}.yaml"), "w", encoding="utf-8") as f:
                yaml.safe_dump(s, f, sort_keys=False, allow_unicode=True)

    rp = os.path.join(args.output_dir, "CONVERSION_REPORT.md")
    rpt.write(rp)
    print(f"[완료] 변환 {count}건, 제외 {len(rpt.skipped)}건, 확인 필요 {len(rpt.todo)}건")
    print(f"       결과: {args.output_dir}/  리포트: {rp}")
    if gen_secrets:
        print(f"       TLS Secret {len(gen_secrets)}건: {args.output_dir}/_secret/ (Git 커밋 금지)")


if __name__ == "__main__":
    main()
