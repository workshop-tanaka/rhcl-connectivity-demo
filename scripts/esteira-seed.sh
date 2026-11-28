#!/usr/bin/env bash
# esteira-seed.sh — a esteira da fase 5 ("Da mao para a esteira") na instancia
# unica: UM participante por cluster, com o ambiente da demo completa.
#
# POR QUE ISTO EXISTE: na fase 5 o participante deixa de rodar 'oc apply'. Ele
# muda a pasta 'esteira/' de um projeto do GitLab por merge request, o
# OpenShift Pipelines (Pipelines as Code) confere o merge request antes do
# merge, e o Argo CD aplica o 'main' no cluster. Na turma (N participantes no
# mesmo cluster) quem montava isso era 'gitlab-turma.sh esteira <userN>', um
# projeto por participante com o sufixo dele em tudo. Aqui nao ha sufixo: o
# cluster e de uma pessoa so, e os nomes sao os que o guia escreve.
#
# O que fica de pe (idempotente: reexecutar reconcilia, nunca duplica):
#
#   GitLab   grupo rhcl/esteira, projeto rhcl/esteira/ambiente (privado)
#              esteira/kustomization.yaml, esteira/planos.yaml  <- o participante
#                  edita por merge request; criados SO se faltarem
#              .tekton/confere.yaml, ci/sem-pipeline.yml, scripts/esteira.sh,
#                  README.md  <- da administracao, reescritos a cada execucao
#              main protegido: push so administrador (60), merge Maintainer (40)
#              plat-eng Maintainer (aprova), app-dev Developer (propoe)
#              merge so com a conferencia verde; webhooks para o Argo CD e para
#                  o Pipelines as Code, liberados na rede local do GitLab
#              deploy token de leitura (o Argo), project access token (o PaC),
#                  PAT do app-dev (o terminal do participante empurra com ele)
#   cluster  openshift-gitops: Secret repo-esteira, AppProject esteira,
#                  Application esteira-local (prune ligado, selfHeal desligado)
#            esteira-ci: ConfigMap conferencia (este scripts/esteira.sh),
#                  Secret gitlab-pac, Repository ambiente, RoleBinding de leitura
#            openshift-gitops/golden-path-personas: chave app-dev com o PAT
#
# Uso:
#   bash scripts/esteira-seed.sh          # ou: bash scripts/provision.sh esteira
#
# Pre-requisitos: oc autenticado; a etapa 'gitlab' (o PAT do root em
# openshift-gitops/golden-path-gitlab-token) e a 'gitops' (Argo CD) feitas;
# OpenShift Pipelines com o Pipelines as Code no ar (a etapa 'cicd', ou a
# 'esteira' do provision.sh, que o instala se faltar).
#
# NENHUM TOKEN E IMPRESSO: as credenciais saem do python em JSON pela saida
# padrao, para uma variavel, e dali vao por stdin ao 'oc apply'.

set -uo pipefail

_here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

_BLD=$'\033[1m'; _RST=$'\033[0m'; _GRN=$'\033[32m'; _YEL=$'\033[33m'; _RED=$'\033[31m'; _BLU=$'\033[34m'
_sec()  { printf '\n%s== %s ==%s\n' "$_BLU$_BLD" "$*" "$_RST"; }
_ok()   { printf '  %s✓%s %s\n' "$_GRN" "$_RST" "$*"; }
_log()  { printf '  %s\n' "$*"; }
_warn() { printf '  %s!%s %s\n' "$_YEL" "$_RST" "$*"; }
_die()  { printf '\n%s[X]%s %s\n' "$_RED" "$_RST" "$*" >&2; exit 1; }

command -v oc >/dev/null || _die "oc nao encontrado"
command -v python3 >/dev/null || _die "python3 nao encontrado"
oc whoami >/dev/null 2>&1 || _die "sem sessao no cluster (oc login)"

# ----- host e token, os dois lidos do cluster (como o gitlab-seed.sh) -------
GL_NS="${GL_NS:-gitlab-system}"
ARGO_NS="${ARGO_NS:-openshift-gitops}"
GITLAB_HOST="${GITLAB_HOST:-$(oc get route -n "$GL_NS" -o jsonpath='{range .items[?(@.spec.to.name=="gitlab-webservice-default")]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1)}"
[[ -n "$GITLAB_HOST" ]] || _die "nao achei a rota do GitLab em ${GL_NS} -- rode: bash scripts/provision.sh gitlab"
TOKEN="${GITLAB_TOKEN:-$(oc get secret golden-path-gitlab-token -n "$ARGO_NS" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)}"
[[ -n "$TOKEN" ]] || _die "token de administracao do GitLab ausente (${ARGO_NS}/golden-path-gitlab-token) -- rode: bash scripts/provision.sh gitlab"

# O CERTIFICADO E CONFERIDO (sem -k, sem --insecure): por aqui passa o token
# de administracao do GitLab. Primeiro a cadeia de confianca da maquina (o
# wildcard de um cluster do RHDP e publico); se nao bastar, a CA do proprio
# ingress, lida do cluster. Se nenhuma valida o host, parar.
CA_BUNDLE=""
if ! curl -s -m 15 -o /dev/null "https://${GITLAB_HOST}/users/sign_in" 2>/dev/null; then
  CA_BUNDLE="$(mktemp)"; trap 'rm -f "$CA_BUNDLE"' EXIT
  oc get cm default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}' > "$CA_BUNDLE" 2>/dev/null
  curl -s -m 15 -o /dev/null --cacert "$CA_BUNDLE" "https://${GITLAB_HOST}/users/sign_in" 2>/dev/null \
    || _die "o certificado de https://${GITLAB_HOST} nao valida nem com a CA do ingress do cluster -- nao sigo sem conferir"
fi

_sec "esteira: o Argo CD passa a aplicar a pasta 'esteira/' de rhcl/esteira/ambiente"
_log "GitLab : https://${GITLAB_HOST}"

ARGO_HOST="$(oc get route openshift-gitops-server -n "$ARGO_NS" -o jsonpath='{.spec.host}' 2>/dev/null)"
[[ -n "$ARGO_HOST" ]] || _die "nao achei o Argo CD do cluster (${ARGO_NS}/openshift-gitops-server) -- rode: bash scripts/provision.sh gitops"
PAC_HOST="$(oc get route pipelines-as-code-controller -n openshift-pipelines -o jsonpath='{.spec.host}' 2>/dev/null)"
[[ -n "$PAC_HOST" ]] || _die "nao achei o Pipelines as Code (openshift-pipelines/pipelines-as-code-controller) -- rode: bash scripts/provision.sh cicd"
[[ -f "${_here}/scripts/esteira.sh" ]] || _die "scripts/esteira.sh nao esta neste repositorio"
[[ -f "${_here}/base/policies-plans/travels-plans.yaml" ]] || _die "base/policies-plans/travels-plans.yaml nao esta neste repositorio"
oc get namespace travel-agency >/dev/null 2>&1 || _die "o namespace travel-agency nao existe -- a demo subiu? (provision.sh platform demo)"

# ----- a rede do GitLab: os dois webhooks tem destino interno ---------------
# Sem isto o GitLab recusa o webhook ("Requests to the local network are not
# allowed"), o Argo so ve o merge minutos depois e o Pipelines as Code nunca
# e avisado -- o merge fica preso em 'ci_must_pass'. Era um passo manual na UI
# (Admin -> Settings -> Network -> Outbound requests), medido em todo cluster
# novo. Aqui entra pela API, e ESTREITO: so os dois hosts vao para a lista de
# excecoes, a lista que ja existir e preservada, e a chave geral
# 'allow_local_requests_from_web_hooks_and_services' continua desligada.
_libera_webhooks() { # <host> [host...]
  local out
  out="$(CA_BUNDLE="$CA_BUNDLE" GITLAB_HOST="$GITLAB_HOST" TOKEN="$TOKEN" HOSTS="$*" python3 - <<'PY'
import os, json, ssl, urllib.request, urllib.error
HOST, TOKEN = os.environ["GITLAB_HOST"], os.environ["TOKEN"]
CTX = ssl.create_default_context(cafile=os.environ.get("CA_BUNDLE") or None)
def call(method, body=None):
    req = urllib.request.Request("https://%s/api/v4/application/settings" % HOST,
                                 data=json.dumps(body).encode() if body is not None else None, method=method,
                                 headers={"PRIVATE-TOKEN": TOKEN, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, context=CTX, timeout=60) as r:
        return json.loads(r.read() or b"{}")
try:
    atual = call("GET").get("outbound_local_requests_whitelist") or []
    novos = [h for h in os.environ["HOSTS"].split() if h not in atual]
    if not novos:
        print("ja"); raise SystemExit
    lista = call("PUT", {"outbound_local_requests_allowlist_raw": "\n".join(atual + novos)}).get("outbound_local_requests_whitelist") or []
    print("ok" if all(h in lista for h in novos) else "nao gravou")
except urllib.error.HTTPError as e:
    print("HTTP %d" % e.code)
PY
)"
  case "$out" in
    ja) _ok "os webhooks da esteira ja estao liberados na rede do GitLab" ;;
    # o GitLab guarda a configuracao em cache: o primeiro webhook logo depois
    # da gravacao ainda era recusado (medido no 7vzw9; o seguinte, segundos
    # depois, passou)
    ok) _ok "GitLab: Argo CD e Pipelines as Code na lista de excecoes de rede local (so eles)"; sleep 20 ;;
    *)  _warn "nao consegui liberar os webhooks na rede do GitLab (${out:-sem resposta}) -- Admin -> Settings -> Network -> Outbound requests: $*" ;;
  esac
}
_libera_webhooks "$ARGO_HOST" "$PAC_HOST"

# O PAT do app-dev so pode ser lido na criacao. Se o Secret que o guarda ja
# tem a chave, nao se reemite; se nao tem (Secret perdido, cluster novo com o
# GitLab restaurado), o token antigo e revogado e sai um novo.
TEM_PAT_APPDEV=0
oc get secret golden-path-personas -n "$ARGO_NS" -o jsonpath='{.data.app-dev}' 2>/dev/null | grep -q . && TEM_PAT_APPDEV=1

PROJ="rhcl/esteira/ambiente"
URL="https://${GITLAB_HOST}/${PROJ}.git"

# ----- o lado do GitLab ------------------------------------------------------
# A credencial sai em JSON pela saida padrao, para uma variavel, e dali vai por
# stdin ao 'oc apply': nunca e impressa. Mensagens de progresso vao por stderr.
cred="$(CA_BUNDLE="$CA_BUNDLE" GITLAB_HOST="$GITLAB_HOST" TOKEN="$TOKEN" PROJ="$PROJ" TEM_PAT_APPDEV="$TEM_PAT_APPDEV" \
        ARGO="https://${ARGO_HOST}/api/webhook" PAC="https://${PAC_HOST}" \
        PLANOS="${_here}/base/policies-plans/travels-plans.yaml" ESTEIRA_SH="${_here}/scripts/esteira.sh" python3 - <<'PY'
import os, sys, json, ssl, secrets, hashlib, base64, datetime, urllib.request, urllib.error, urllib.parse
HOST, TOKEN, PROJ = os.environ["GITLAB_HOST"], os.environ["TOKEN"], os.environ["PROJ"]
ARGO, PAC = os.environ["ARGO"], os.environ["PAC"]
CTX = ssl.create_default_context(cafile=os.environ.get("CA_BUNDLE") or None)
q = lambda s: urllib.parse.quote(s, safe="")
def call(method, path, body=None):
    req = urllib.request.Request("https://%s/api/v4%s" % (HOST, path), data=json.dumps(body).encode() if body is not None else None,
                                 method=method, headers={"PRIVATE-TOKEN": TOKEN, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=60) as r:
            raw = r.read(); return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read()
        try: return e.code, json.loads(raw)
        except Exception: return e.code, {"message": raw[:200].decode("utf-8", "replace")}
def diz(m): sys.stderr.write("    " + m + "\n")
def falha(m): sys.stderr.write("    [X] " + m + "\n"); sys.exit(1)
def msg(d): return str((d or {}).get("message") or (d or {}).get("error") or d)[:160]

# ----- 1. grupo rhcl/esteira e o projeto ambiente ---------------------------
def grupo(path, nome, parent=None, vis="private"):
    st, d = call("GET", "/groups/" + q(path))
    if st == 200: return d["id"]
    body = {"name": nome, "path": path.rsplit("/", 1)[-1], "visibility": vis}
    if parent: body["parent_id"] = parent
    st, d = call("POST", "/groups", body)
    if st not in (200, 201): falha("nao consegui criar o grupo %s: %s" % (path, msg(d)))
    diz("grupo %s criado" % path); return d["id"]
raiz = grupo("rhcl", "RHCL", vis="public")
gid = grupo("rhcl/esteira", "Esteira", raiz)
st, p = call("GET", "/projects/" + q(PROJ))
if st == 200:
    pid = p["id"]; diz("projeto %s ja existe" % PROJ)
else:
    st, p = call("POST", "/projects", {"name": "ambiente", "path": "ambiente", "namespace_id": gid, "visibility": "private",
                 "description": "A esteira da fase 5: o que esta em esteira/, no main, o Argo CD aplica em travel-agency.",
                 "initialize_with_readme": True, "default_branch": "main"})
    if st not in (200, 201): falha("nao consegui criar o projeto %s: %s" % (PROJ, msg(p)))
    pid = p["id"]; diz("projeto %s criado" % PROJ)

# ----- 2. os arquivos ---------------------------------------------------------
# Dois conjuntos. Os da pasta esteira/ sao DO PARTICIPANTE: criados so se
# faltarem, e nunca reescritos (a historia deles e a prova da fase). Os demais
# sao DA ADMINISTRACAO e sao reconciliados a cada execucao, por hash de blob
# (um commit so quando algo mudou, como o gitlab-seed.sh faz).
KUST = """# O QUE A ESTEIRA APLICA. O Argo CD le esta pasta, no branch main, e aplica no
# cluster o que estiver aqui. Mudar um arquivo desta pasta por merge request e
# mudar o cluster: ninguem roda 'oc apply'.
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - planos.yaml
"""
# A CONFERENCIA ANTES DO MERGE. Roda em esteira-ci. Duas regras:
#   - o merge request so muda a pasta 'esteira/' (nem este arquivo, nem nada
#     fora dela);
#   - 'esteira.sh confere', o MESMO do terminal, mas a copia que a
#     administracao pos no ConfigMap 'conferencia' -- nao a do branch.
TEKTON = """# A CONFERENCIA ANTES DO MERGE (fase 5). Arquivo da administracao: o
# Pipelines as Code le este pipeline do 'main', nunca do branch do merge
# request, e o merge request que mexe nele e recusado pela propria conferencia.
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  name: confere
  annotations:
    pipelinesascode.tekton.dev/on-event: "[pull_request]"
    pipelinesascode.tekton.dev/on-target-branch: "[main]"
    pipelinesascode.tekton.dev/max-keep-runs: "5"
spec:
  pipelineSpec:
    tasks:
      - name: confere
        taskSpec:
          volumes:
            - {name: credencial, secret: {secretName: "{{ git_auth_secret }}"}}
            - {name: conferencia, configMap: {name: conferencia}}
          steps:
            - name: confere
              image: quay.io/rhpds/openshift-showroom-terminal-ocp:latest
              env: [{name: HOME, value: /tmp}]
              volumeMounts:
                - {name: credencial, mountPath: /credencial, readOnly: true}
                - {name: conferencia, mountPath: /conferencia, readOnly: true}
              script: |
                set -eu
                # copia: o volume do Secret e somente leitura, e o 'store' tenta regravar
                cp /credencial/.git-credentials /tmp/.git-credentials
                git config --global credential.helper "store --file /tmp/.git-credentials"
                git clone -q https://%(host)s/%(proj)s.git /tmp/w
                cd /tmp/w && git checkout -q "{{ revision }}" && git fetch -q origin main
                # --no-renames: com deteccao de renomeacao o git so lista o nome NOVO, e
                # mover .tekton/confere.yaml para esteira/ passaria (apontado pela revisao
                # de seguranca). -z e quotePath=false: o nome sai cru, sem aspas.
                fora="$(git -c core.quotePath=false diff --no-renames --name-only -z FETCH_HEAD...HEAD | tr '\\0' '\\n' | grep -vE '^esteira/' || true)"
                if [ -n "$fora" ]; then
                  echo "    NAO o merge request so pode mudar a pasta esteira/:"; echo "$fora" | sed 's/^/          /'
                  echo; echo "    RECUSADO: tire do merge request o que esta fora de esteira/"; exit 1
                fi
                ESTEIRA_NS=travel-agency ESTEIRA_RAIZ=/tmp/w bash /conferencia/esteira.sh confere
""" % {"host": HOST, "proj": PROJ}
# O CI DO GITLAB APONTA PARA ESTE ARQUIVO, e ele nao cria pipeline: quem
# confere o merge request e o OpenShift Pipelines. Apontar para um arquivo que
# nao existe NAO serve -- o GitLab cria um pipeline com erro de configuracao a
# cada push, e ele trava o merge (medido no 7kp5j em 2026-10-16). O job 'nada'
# existe porque o GitLab valida os jobs ANTES das regras do workflow: sem um
# job visivel o pipeline nasce com erro em vez de nao nascer.
SEM_PIPELINE = """# O CI do GitLab deste projeto aponta para este arquivo, e ele nao cria
# pipeline. A conferencia do merge request e do OpenShift Pipelines (Pipelines
# as Code), que publica o resultado no merge request.
workflow:
  rules:
    - when: never
nada:
  script: ["true"]
  rules:
    - when: never
"""
LEIAME = """# ambiente -- a esteira da fase 5

O que esta em `esteira/`, no branch `main`, o **Argo CD** do cluster aplica no
namespace `travel-agency` (Application `esteira-local`). Ninguem roda
`oc apply`: a mudanca entra por **merge request**.

| quem | papel | o que faz |
| --- | --- | --- |
| `app-dev` | Developer | edita `esteira/` num branch e abre o merge request |
| `app-dev` ou `plat-eng` | -- | espera a conferencia **Pipelines as Code CI / confere** |
| `plat-eng` | Maintainer | aceita o merge; o Argo CD aplica |

O `main` nao aceita push direto. A conferencia (`.tekton/confere.yaml`, lida
do `main`) recusa merge request que mexa fora de `esteira/` e roda
`scripts/esteira.sh confere` sobre a pasta. Os arquivos fora de `esteira/`
sao da administracao (`scripts/esteira-seed.sh` do repositorio da demo).

No terminal: `bash scripts/esteira.sh estado | espera | historico | confere`.
"""
def blob_sha(data: bytes) -> str:
    h = hashlib.sha1(); h.update(b"blob %d\0" % len(data)); h.update(data); return h.hexdigest()
st, tree = call("GET", "/projects/%d/repository/tree?recursive=true&per_page=100&ref=main" % pid)
rem = {e["path"]: e["id"] for e in (tree if st == 200 else []) if e["type"] == "blob"}
do_participante = {"esteira/kustomization.yaml": KUST.encode(),
                   "esteira/planos.yaml": open(os.environ["PLANOS"], "rb").read()}
da_administracao = {".tekton/confere.yaml": TEKTON.encode(), "ci/sem-pipeline.yml": SEM_PIPELINE.encode(),
                    "scripts/esteira.sh": open(os.environ["ESTEIRA_SH"], "rb").read(), "README.md": LEIAME.encode()}
acoes = [{"action": "create", "file_path": rel, "content": base64.b64encode(raw).decode(), "encoding": "base64"}
         for rel, raw in sorted(do_participante.items()) if rel not in rem]
if acoes: diz("pasta esteira/ criada (%d arquivo(s))" % len(acoes))
else: diz("pasta esteira/ ja existe -- e do participante, nao toquei")
n_adm = 0
for rel, raw in sorted(da_administracao.items()):
    if rem.get(rel) == blob_sha(raw): continue
    acoes.append({"action": "update" if rel in rem else "create", "file_path": rel,
                  "content": base64.b64encode(raw).decode(), "encoding": "base64"}); n_adm += 1
if acoes:
    st, d = call("POST", "/projects/%d/repository/commits" % pid, {"branch": "main", "commit_message": "esteira: o que o Argo CD aplica e a conferencia antes do merge",
                 "actions": acoes, "author_name": "Workshop", "author_email": "workshop@example.invalid"})
    if st not in (200, 201): falha("nao consegui gravar os arquivos do projeto: %s" % msg(d))
    if n_adm: diz("%d arquivo(s) da administracao gravados (.tekton, ci, scripts, README)" % n_adm)
else: diz("arquivos da administracao em dia")

# ----- 3. quem propoe e quem aprova -------------------------------------------
# As personas vivem no Keycloak (setup-identity.sh); no GitLab a conta nasce
# ou e ligada aqui, com a identidade 'openid_connect' e o mesmo e-mail, para o
# botao Keycloak da tela de login cair na conta certa (o OmniAuth tambem liga
# pelo e-mail, mas a identidade gravada tira a dependencia disso).
#   plat-eng  Maintainer (40): aceita o merge request. Ja existe desde o
#             gitlab-seed.sh (Maintainer em rhcl/apis).
#   app-dev   Developer (30): propoe. Nao existe no GitLab ate aqui.
# QUEM PROPOE NAO APROVA, e no mesmo cluster o participante faz os dois papeis
# com dois logins -- medido na turma (user5 do mz8j7, 2026-10-26): o Developer
# abre, o merge dele e recusado, o Maintainer aceita.
def usuario(login, nome, email):
    st, us = call("GET", "/users?username=" + q(login))
    if st == 200 and us: u = us[0]
    else:
        st, u = call("POST", "/users", {"username": login, "name": nome, "email": email, "password": secrets.token_urlsafe(24),
                     "skip_confirmation": True, "provider": "openid_connect", "extern_uid": login, "can_create_group": False})
        if st not in (200, 201): diz("AVISO: nao consegui criar %s no GitLab (%s)" % (login, msg(u))); return None
        diz("conta %s criada no GitLab (login pelo Keycloak)" % login)
    st, full = call("GET", "/users/%d" % u["id"])
    if st == 200 and not any(i.get("provider") == "openid_connect" for i in full.get("identities", [])):
        st, _ = call("PUT", "/users/%d" % u["id"], {"provider": "openid_connect", "extern_uid": login})
        if st == 200: diz("%s: identidade Keycloak ligada a conta do GitLab" % login)
    return u["id"]
def membro(uid, nivel, papel, login):
    st, _ = call("POST", "/projects/%d/members" % pid, {"user_id": uid, "access_level": nivel})
    if st == 409: st, _ = call("PUT", "/projects/%d/members/%d" % (pid, uid), {"access_level": nivel})
    if st in (200, 201): return True
    diz("AVISO: nao consegui fazer %s %s do projeto (HTTP %s)" % (login, papel, st)); return False
uid_plat = usuario("plat-eng", "Plataforma", "plataforma@example.invalid")
uid_dev = usuario("app-dev", "Desenvolvedor da Aplicacao", "app-dev@example.invalid")
if uid_plat and membro(uid_plat, 40, "Maintainer", "plat-eng") and uid_dev and membro(uid_dev, 30, "Developer", "app-dev"):
    diz("app-dev propoe (Developer), plat-eng aprova (Maintainer)")
# ninguem cria projeto no grupo: a esteira e a conferencia existem para UM
# projeto, e um projeto paralelo nao passaria por nenhuma das duas
st, _ = call("PUT", "/groups/%d" % gid, {"project_creation_level": "noone", "subgroup_creation_level": "owner"})
if st != 200: diz("AVISO: nao consegui travar a criacao de projeto em rhcl/esteira (HTTP %s)" % st)

# O PAT do app-dev: e com ele que o terminal do participante clona e empurra
# (a conta e do Keycloak, sem senha local -- o git por HTTPS exige token). Vai
# para openshift-gitops/golden-path-personas, chave app-dev, como os PATs das
# outras personas (gitlab-seed.sh). So a criacao devolve o valor.
pat_dev = None
if uid_dev:
    st, ts = call("GET", "/personal_access_tokens?user_id=%d" % uid_dev)
    ativos = [t for t in (ts if st == 200 and isinstance(ts, list) else []) if t.get("name") == "esteira" and t.get("active", True)]
    if ativos and os.environ["TEM_PAT_APPDEV"] == "1": diz("PAT do app-dev ja emitido e guardado")
    else:
        for t in ativos: call("DELETE", "/personal_access_tokens/%d" % t["id"])
        venc = (datetime.date.today() + datetime.timedelta(days=300)).isoformat()
        st, t = call("POST", "/users/%d/personal_access_tokens" % uid_dev, {"name": "esteira", "scopes": ["api", "write_repository"], "expires_at": venc})
        if st in (200, 201): pat_dev = t.get("token"); diz("PAT do app-dev emitido (vai para golden-path-personas)")
        else: diz("AVISO: nao consegui emitir o PAT do app-dev (%s) -- o terminal nao tera com que empurrar" % msg(t))

# ----- 4. o token de leitura do Argo (o anterior sai antes) --------------------
st, toks = call("GET", "/projects/%d/deploy_tokens" % pid)
for t in toks if st == 200 else []:
    if t.get("name") == "argocd-esteira": call("DELETE", "/projects/%d/deploy_tokens/%d" % (pid, t["id"]))
st, tk = call("POST", "/projects/%d/deploy_tokens" % pid, {"name": "argocd-esteira", "scopes": ["read_repository"]})
if st not in (200, 201): falha("nao consegui emitir o token de leitura do Argo: %s" % msg(tk))

# ----- 5. o main so aceita merge request --------------------------------------
# SEM ISTO A CONFERENCIA E DECORACAO: quem empurra direto no main pula o merge
# request e o pipeline. Falhar aqui para tudo (fail-closed).
#   push 60 (so administrador): nem o Maintainer empurra no main, so aceita
#   merge request; a administracao segue escrevendo (este script). Com push 0
#   nem ela escrevia (403, medido na turma). merge 40: so o Maintainer aceita.
call("DELETE", "/projects/%d/protected_branches/main" % pid)
st, d = call("POST", "/projects/%d/protected_branches" % pid, {"name": "main", "push_access_level": 60, "merge_access_level": 40, "allow_force_push": False})
if st not in (200, 201): falha("nao consegui proteger o main: %s -- a esteira NAO sobe sem isso" % msg(d))
diz("o main so aceita merge request, aceito pelo Maintainer (push direto: so a administracao)")
# merge por commit de merge ('merge'): e nele que o 'git revert -m 1' do guia
# se apoia; com fast-forward ou squash o merge nao teria um commit para desfazer
st, d = call("PUT", "/projects/%d" % pid, {"builds_access_level": "enabled", "ci_config_path": "ci/sem-pipeline.yml", "auto_devops_enabled": False,
             "only_allow_merge_if_pipeline_succeeds": True, "allow_merge_on_skipped_pipeline": False, "merge_method": "merge",
             "remove_source_branch_after_merge": False, "ci_pipeline_variables_minimum_override_role": "no_one_allowed"})
diz("o merge so passa com a conferencia verde" if st == 200 else "AVISO: nao consegui ligar a conferencia no projeto (HTTP %s: %s)" % (st, msg(d)))

# ----- 6. o Pipelines as Code: token do projeto e webhook ----------------------
# Token DO PROJETO, Developer, para ler o repositorio e publicar o status. O
# anterior sai antes. Project access tokens existem no GitLab Free.
st, ts = call("GET", "/projects/%d/access_tokens" % pid)
for t in ts if st == 200 else []:
    if t.get("name") == "pipelines-as-code" and t.get("active"): call("DELETE", "/projects/%d/access_tokens/%d" % (pid, t["id"]))
venc = (datetime.date.today() + datetime.timedelta(days=300)).isoformat()
st, pt = call("POST", "/projects/%d/access_tokens" % pid, {"name": "pipelines-as-code", "scopes": ["api"], "access_level": 30, "expires_at": venc})
if st not in (200, 201): falha("nao consegui emitir o token do Pipelines as Code: %s" % msg(pt))
segredo = secrets.token_hex(20)
st, hs = call("GET", "/projects/%d/hooks" % pid)
for h in hs if st == 200 else []:
    if h.get("url") in (PAC, ARGO): call("DELETE", "/projects/%d/hooks/%d" % (pid, h["id"]))
st, d = call("POST", "/projects/%d/hooks" % pid, {"url": PAC, "token": segredo, "push_events": True, "merge_requests_events": True,
             "note_events": True, "enable_ssl_verification": True})
if st in (200, 201): diz("webhook do merge request para o Pipelines as Code registrado")
else: diz("AVISO: o GitLab recusou o webhook do Pipelines as Code (HTTP %s: %s) -- SEM ELE A CONFERENCIA NAO RODA e o merge fica preso" % (st, msg(d)))
# o webhook de push para o Argo. Falhar aqui nao para a esteira: ela fica lenta (minutos), e isso e dito.
st, d = call("POST", "/projects/%d/hooks" % pid, {"url": ARGO, "push_events": True, "enable_ssl_verification": True})
if st in (200, 201): diz("webhook de push para o Argo CD registrado")
else: diz("AVISO: o GitLab recusou o webhook do Argo (HTTP %s: %s) -- a mudanca vai esperar o intervalo do Argo, minutos" % (st, msg(d)))
json.dump({"username": tk["username"], "password": tk["token"], "pac": pt["token"], "segredo": segredo, "pat_dev": pat_dev}, sys.stdout)
PY
)" || cred=""
[[ -n "$cred" ]] || _die "o lado do GitLab falhou -- nada foi alterado no cluster"

# ----- o lado do cluster -----------------------------------------------------
# 1. a credencial de leitura do repositorio, presa ao projeto 'esteira' do Argo
printf '%s' "$cred" | URL="$URL" NS="$ARGO_NS" python3 -c '
import os, sys, json
c = json.load(sys.stdin)
json.dump({"apiVersion": "v1", "kind": "Secret",
  "metadata": {"name": "repo-esteira", "namespace": os.environ["NS"], "labels": {"argocd.argoproj.io/secret-type": "repository", "rhcl.demo/esteira": "ambiente"}},
  "stringData": {"type": "git", "url": os.environ["URL"], "username": c["username"], "password": c["password"], "project": "esteira"}}, sys.stdout)' \
  | oc apply -f - >/dev/null || _die "nao consegui gravar a credencial do repositorio no Argo"
_ok "credencial de leitura do repositorio gravada (${ARGO_NS}/repo-esteira)"

# 2. o PAT do app-dev, junto aos das outras personas
if printf '%s' "$cred" | python3 -c 'import sys,json; sys.exit(0 if json.load(sys.stdin).get("pat_dev") else 1)'; then
  printf '%s' "$cred" | NS="$ARGO_NS" python3 -c '
import os, sys, json, base64, subprocess
c = json.load(sys.stdin)
r = subprocess.run(["oc", "get", "secret", "golden-path-personas", "-n", os.environ["NS"], "-o", "json"], capture_output=True)
atual = json.loads(r.stdout).get("data", {}) if r.returncode == 0 else {}
atual["app-dev"] = base64.b64encode(c["pat_dev"].encode()).decode()
json.dump({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "golden-path-personas", "namespace": os.environ["NS"]}, "data": atual}, sys.stdout)' \
    | oc apply -f - >/dev/null && _ok "PAT do app-dev em ${ARGO_NS}/golden-path-personas (chave app-dev)" \
    || _warn "nao consegui gravar o PAT do app-dev em golden-path-personas"
fi

# 3. a conferencia: namespace proprio, o script da administracao, a credencial
#    do Pipelines as Code e o Repository que a liga ao projeto. O ROTULO NAO E
#    'rhcl.demo/tenant' (na turma ele dava admin ao participante no namespace,
#    e quem e admin aqui troca o Repository e o script -- desliga o portao).
CI_NS="esteira-ci"
{ oc get namespace "$CI_NS" >/dev/null 2>&1 || oc create namespace "$CI_NS" >/dev/null; } \
  && oc label namespace "$CI_NS" "rhcl.demo/esteira-de=ambiente" --overwrite >/dev/null \
  && oc create configmap conferencia -n "$CI_NS" --from-file=esteira.sh="${_here}/scripts/esteira.sh" --dry-run=client -o yaml | oc apply -f - >/dev/null \
  && printf '%s' "$cred" | CI="$CI_NS" python3 -c '
import os, sys, json
c = json.load(sys.stdin)
json.dump({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "gitlab-pac", "namespace": os.environ["CI"]},
           "stringData": {"provider.token": c["pac"], "webhook.secret": c["segredo"]}}, sys.stdout)' | oc apply -f - >/dev/null \
  && oc apply -f - >/dev/null <<EOF
apiVersion: pipelinesascode.tekton.dev/v1alpha1
kind: Repository
metadata: {name: ambiente, namespace: ${CI_NS}}
spec:
  url: "https://${GITLAB_HOST}/${PROJ}"
  git_provider:
    url: "https://${GITLAB_HOST}"
    secret: {name: gitlab-pac, key: provider.token}
    webhook_secret: {name: gitlab-pac, key: webhook.secret}
  settings:
    # a DEFINICAO do pipeline e lida do main, nao do branch do merge request:
    # quem abre o merge request nao escolhe o pipeline que o confere
    pipelinerun_provenance: default_branch
---
# as personas VEEM a conferencia rodar (logs, resultado), e nao mudam nada aqui.
# O participante e cluster-admin e nao precisa disto; e para a leitura 'quem
# usa a esteira responde yes/no/no' do guia valer tambem nas personas.
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: rhcl-esteira-ve, namespace: ${CI_NS}}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
subjects:
  - {kind: User, apiGroup: rbac.authorization.k8s.io, name: plat-eng}
  - {kind: User, apiGroup: rbac.authorization.k8s.io, name: app-dev}
EOF
# SEM A CONFERENCIA NAO HA ESTEIRA: com a Application de pe e o Repository
# faltando, o merge request fica preso em 'ci_must_pass' para sempre e nada
# acusa (user10 do ksw2c, 2026-10-29). Aqui a falha para antes do Argo.
if [[ $? -eq 0 ]]; then _ok "conferencia no OpenShift Pipelines (${CI_NS}: ConfigMap conferencia, Repository ambiente)"
else cred=""; _die "a conferencia nao ficou de pe em ${CI_NS} -- a Application do Argo NAO foi criada; reexecute: bash scripts/esteira-seed.sh"; fi
cred=""

# 4. o projeto e a Application do Argo
oc apply -f - >/dev/null <<EOF || _die "o cluster recusou o projeto ou a Application do Argo"
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata: {name: esteira, namespace: ${ARGO_NS}, labels: {rhcl.demo/esteira: ambiente}}
spec:
  description: "a esteira da fase 5: so o repositorio ambiente, so o namespace travel-agency, so os tipos da borda"
  sourceRepos: ["${URL}"]
  destinations: [{server: https://kubernetes.default.svc, namespace: travel-agency}]
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - {group: extensions.kuadrant.io, kind: PlanPolicy}
    - {group: kuadrant.io, kind: AuthPolicy}
    - {group: kuadrant.io, kind: RateLimitPolicy}
    - {group: gateway.networking.k8s.io, kind: HTTPRoute}
  # A TELA DO ARGO CD, SO LEITURA, para as personas. O login da console do
  # participante (cluster-admin) ja entra pela RBAC global; 'groups' casa com
  # os escopos que o Argo le do login ([groups, preferred_username]).
  roles:
    - name: participante
      description: "plat-eng e app-dev veem a esteira, sem agir"
      groups: ["plat-eng", "app-dev"]
      policies:
        - "p, proj:esteira:participante, applications, get, esteira/*, allow"
        - "p, proj:esteira:participante, logs, get, esteira/*, allow"
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: esteira-local, namespace: ${ARGO_NS}, labels: {rhcl.demo/esteira: ambiente}}
spec:
  project: esteira
  source: {repoURL: "${URL}", targetRevision: main, path: esteira}
  destination: {server: https://kubernetes.default.svc, namespace: travel-agency}
  syncPolicy:
    # PODA LIGADA: tirar um arquivo da pasta tira o objeto do cluster -- e o
    # "Git manda" da fase. Medido no 7kp5j: com a poda desligada, o revert de
    # uma rota a deixava no cluster, orfa, e a esteira ficava OutOfSync.
    # Auto-correcao continua DESLIGADA, de proposito: o desvio tem de aparecer.
    automated: {prune: true, selfHeal: false}
    retry: {limit: 1, backoff: {duration: 5s, factor: 1, maxDuration: 10s}}
EOF
_ok "Application esteira-local criada no Argo CD (projeto esteira)"
# A CREDENCIAL DE LEITURA E NOVA A CADA RODADA, e o Argo guarda a ultima
# comparacao: na turma a Application ficou 'Unknown' com "HTTP Basic: Access
# denied" ate um refresh forcado. Pedir o refresh aqui tira a sorte da conta.
oc annotate application esteira-local -n "$ARGO_NS" argocd.argoproj.io/refresh=hard --overwrite >/dev/null 2>&1 \
  || _warn "nao consegui pedir o refresh da esteira-local -- se ficar Unknown: oc annotate application esteira-local -n ${ARGO_NS} argocd.argoproj.io/refresh=hard --overwrite"

printf '\n'
_log "projeto   : https://${GITLAB_HOST}/${PROJ}"
_log "propoe    : app-dev (Developer)   aprova: plat-eng (Maintainer)   -- os dois pelo botao Keycloak"
_log "terminal  : git clone ${URL}  (usuario app-dev, senha = o PAT em ${ARGO_NS}/golden-path-personas, chave app-dev)"
_log "confira   : bash scripts/esteira.sh estado   e   oc get pipelinerun -n ${CI_NS}"
