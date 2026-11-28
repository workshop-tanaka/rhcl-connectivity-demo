#!/usr/bin/env bash
# setup-gitlab.sh — liga a integracao GitLab no RHDH.
#
# O que isto habilita:
#   - a action publish:gitlab (o template rhcl-api-product cria o PROJETO de
#     verdade, em rhcl/apis)
#   - as actions publish:gitlab:merge-request (assinatura e canary)
#
# POR QUE E SEPARADO do setup-github.sh: as duas camadas convivem. O GitHub
# continua sendo de onde o RHDH LE os templates e os TechDocs -- e o repo base,
# de administracao e setup. O GitLab e para onde o golden path ESCREVE. Ver
# docs/GITOPS-GITLAB.md secao 1.
#
# NAO mexe no login: o portal continua em 'guest'.
#
# Host e token sao LIDOS DO CLUSTER, nao passados por argumento: a rota vem de
# gitlab-system e o PAT do secret que a etapa 'gitlab' do provision.sh fabrica.
# Fixar host aqui repetiria a armadilha do appsDomain.
#
# Uso:
#   bash setup-gitlab.sh
#
# Pre-requisitos: oc autenticado, envsubst, e 'provision.sh gitlab' concluida.

set -uo pipefail

_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${_here}/lib.sh" || { echo "rhdh/lib.sh ausente" >&2; exit 1; }

_need oc envsubst
_need_cluster

RHDH_NS="${RHDH_NS:-$(_discover_rhdh_ns)}"
export RHDH_NS

# ----- 1. host e token, do cluster -----------------------------------------
GITLAB_HOST="${GITLAB_HOST:-$(oc get route -n gitlab-system \
  -o jsonpath='{range .items[?(@.spec.to.name=="gitlab-webservice-default")]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1)}"
[[ -n "$GITLAB_HOST" ]] || _die "rota do GitLab nao encontrada em gitlab-system. Rode: bash scripts/provision.sh gitlab"

GITLAB_TOKEN="${GITLAB_TOKEN:-$(oc get secret golden-path-gitlab-token -n openshift-gitops \
  -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)}"
[[ -n "$GITLAB_TOKEN" ]] || _die "secret golden-path-gitlab-token ausente. Rode: bash scripts/provision.sh gitlab"

_log "GitLab: https://${GITLAB_HOST}"

# ----- 2. valida o token antes de gravar ------------------------------------
# Sem isto, um token invalido so aparece quando alguem clica em Create e o
# publish falha -- ao vivo, no Ato 6.
_who="$(curl -s -m 20 -H "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
  "https://${GITLAB_HOST}/api/v4/user" 2>/dev/null \
  | python3 -c 'import sys,json; print(json.load(sys.stdin).get("username",""))' 2>/dev/null)"
[[ -n "$_who" ]] || _die "o token nao autentica em https://${GITLAB_HOST}/api/v4/user"
_ok "token valido (usuario ${_who})"

# ----- 3. o grupo de destino existe? ----------------------------------------
_grp="$(curl -s -m 20 -H "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
  "https://${GITLAB_HOST}/api/v4/groups/rhcl%2Fapis" 2>/dev/null \
  | python3 -c 'import sys,json; print(json.load(sys.stdin).get("full_path",""))' 2>/dev/null)"
if [[ "$_grp" == "rhcl/apis" ]]; then
  _ok "grupo de destino rhcl/apis presente"
else
  _warn "grupo rhcl/apis ausente — o publish:gitlab vai falhar." \
        "rode: bash scripts/gitlab-seed.sh"
fi

# ----- 3b. OAuth application, para o GitLab ser o IdP do portal ------------
# O portal saiu do guest e entra pelo GitLab. Sem esta application o login nao
# existe -- e num cluster novo ninguem adivinharia recria-la.
#
# ESCOPOS: 'read_user' e o que o provider do Backstage pede no sign-in, e
# FALTAVA na primeira versao. O sintoma e do lado do GitLab, na tela de
# autorizacao, e nao diz qual escopo:
#   "The requested scope is invalid, unknown, or malformed."
# 'api' e o que o requestUserCredentials dos templates soma para poder escrever.
#
# A API do GitLab NAO atualiza application -- so GET, POST e DELETE. Entao
# reconciliar e apagar e recriar, o que ROTACIONA client_id e secret e exige o
# restart do RHDH. Por isso so recria quando o callback ou os escopos mudaram.
_RH="$(oc get route -n "$RHDH_NS" -o jsonpath='{range .items[?(@.spec.to.name=="backstage-developer-hub")]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1)"
if [[ -z "$_RH" ]]; then
  _warn "rota do RHDH nao encontrada — OAuth application nao configurada"
else
  export GITLAB_HOST GITLAB_TOKEN RHDH_NS _RH
  python3 - <<'PYOAUTH'
import os, sys, json, ssl, base64, subprocess, urllib.request, urllib.error
host, tok = os.environ["GITLAB_HOST"], os.environ["GITLAB_TOKEN"]
ns, rhdh = os.environ["RHDH_NS"], os.environ["_RH"]
CB = f"https://{rhdh}/api/auth/gitlab/handler/frame"
# EXATAMENTE o que o Backstage pede, e nada mais. Nao e escolha: a lista foi
# LIDA da URL de authorize que ele monta.
#
#   sign-in                 scope=read_user
#   requestUserCredentials  scope=read_user read_api read_repository
#                                 write_repository api
#
# O segundo conjunto e FIXO do provider GitLab do Backstage -- o
# 'additionalScopes: gitlab: [api]' dos templates nao o define, so soma. Foi o
# que custou tres rotacoes de client_id para descobrir, porque a mensagem do
# GitLab ("The requested scope is invalid, unknown, or malformed") nao diz qual
# escopo falta.
#
# SEM openid/profile/email. Eles estavam na lista quando o sign-in comecou a
# falhar mesmo com read_user registrado; a combinacao deles com os escopos
# granulares e a suspeita. Nao sao necessarios: o sign-in pede so read_user, e
# o resolver casa por username, nao por claim de OIDC.
#
# COMO DIAGNOSTICAR se voltar a falhar: a URL da tela de erro do GitLab TRAZ o
# scope pedido. Compare com esta lista antes de mexer em qualquer outra coisa.
WANT = ["read_user", "read_api", "read_repository", "write_repository", "api"]
ctx = ssl.create_default_context()
def call(m, p, b=None):
    d = json.dumps(b).encode() if b is not None else None
    r = urllib.request.Request(f"https://{host}/api/v4{p}", data=d, method=m,
        headers={"PRIVATE-TOKEN": tok, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(r, context=ctx, timeout=60) as x:
            raw = x.read(); return x.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try: return e.code, json.loads(raw)
        except Exception: return e.code, {"message": raw.decode()[:200]}

st, apps = call("GET", "/applications")
atual = next((a for a in (apps or []) if a.get("application_name") == "rhcl-portal"), None)
if atual and atual.get("callback_url") == CB and set(atual.get("scopes") or []) == set(WANT):
    print("  [OK] OAuth application ja correta (nao rotacionada)")
    sys.exit(0)
if atual:
    call("DELETE", f"/applications/{atual['id']}")
    print("  [*] callback ou escopos mudaram — recriando (client_id sera rotacionado)")
st, d = call("POST", "/applications", {
    "name": "rhcl-portal", "redirect_uri": CB,
    "scopes": " ".join(WANT), "confidential": "true"})
if st not in (200, 201):
    print("  [!] falha ao criar a OAuth application:", str(d.get("message"))[:160]); sys.exit(1)
man = {"apiVersion": "v1", "kind": "Secret",
       "metadata": {"name": "rhdh-gitlab-oauth", "namespace": ns},
       "data": {"GITLAB_OAUTH_CLIENT_ID": base64.b64encode(d["application_id"].encode()).decode(),
                "GITLAB_OAUTH_CLIENT_SECRET": base64.b64encode(d["secret"].encode()).decode()}}
r = subprocess.run(["oc", "apply", "-f", "-"], input=json.dumps(man).encode(), capture_output=True)
print("  [OK] OAuth application criada" if r.returncode == 0
      else "  [!] secret nao gravado: " + r.stderr.decode()[:120])
PYOAUTH
fi

# ----- 4. secret e app-config ----------------------------------------------
export GITLAB_HOST
oc create secret generic rhdh-gitlab-secret -n "$RHDH_NS" \
  --from-literal=GITLAB_TOKEN="$GITLAB_TOKEN" \
  --from-literal=GITLAB_HOST="$GITLAB_HOST" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null \
  || _die "falha ao criar rhdh-gitlab-secret."
_ok "rhdh-gitlab-secret gravado em ${RHDH_NS}"

# baseUrl e apiBaseUrl explicitos: sem eles o Backstage assume gitlab.com para
# host que nao reconhece, e o publish vai para o lugar errado sem erro claro.
#
# ATENCAO ao '${GITLAB_TOKEN}' abaixo: SEM barra invertida. O heredoc e quoted
# (<<'EOF'), entao o shell nao expande nada, e o envsubst com whitelist so
# substitui RHDH_NS e GITLAB_HOST -- a variavel do token passa intacta, que e o
# que o Backstage precisa resolver em runtime.
#
# Escapar como '\${GITLAB_TOKEN}' grava a BARRA no ConfigMap. O sintoma nao
# aponta para ca: o publish:gitlab falha com 'GitbeakerRequestError:
# Unauthorized', que parece token errado -- e o token esta certo, no secret e
# na variavel do container. Medido em 2026-08-25.
envsubst '${RHDH_NS} ${GITLAB_HOST}' <<'EOF' | oc apply -f - >/dev/null \
  || _die "falha ao aplicar o app-config do GitLab."
apiVersion: v1
kind: ConfigMap
metadata:
  name: app-config-rhdh-gitlab
  namespace: ${RHDH_NS}
data:
  app-config-gitlab.yaml: |
    integrations:
      gitlab:
        - host: ${GITLAB_HOST}
          token: ${GITLAB_TOKEN}
          baseUrl: https://${GITLAB_HOST}
          apiBaseUrl: https://${GITLAB_HOST}/api/v4
    # O provider de auth vem JUNTO com a credencial que o alimenta -- ele
    # morava no app-config base, e la derrubava o boot do cluster virgem
    # (install.sh roda antes de existir a OAuth application; o plugin 'auth'
    # morre com 'Missing required config value'). Mapas de providers se
    # mesclam entre app-configs, entao o oidc do base e este gitlab convivem.
    # GITLAB_OAUTH_* fica fora da whitelist do envsubst e passa intacto: quem
    # resolve e o Backstage em runtime, do secret rhdh-gitlab-oauth.
    auth:
      providers:
        gitlab:
          production:
            clientId: ${GITLAB_OAUTH_CLIENT_ID}
            clientSecret: ${GITLAB_OAUTH_CLIENT_SECRET}
            audience: https://${GITLAB_HOST}
            # Sem resolver explicito o RHDH 1.49 casa o usuario do GitLab pela
            # anotacao gitlab.<host>/user-id, que as personas do catalogo nao
            # tem -- e o template 1 morria em 'User not found' depois do
            # 'Authorize rhcl-portal' (27zfm, 2026-11-28). As personas sao
            # entidades User com o MESMO nome de usuario do GitLab (plat-eng,
            # app-dev, acme-trips...), entao o casamento e pelo nome. Isso so
            # e seguro porque o GitLab deste cluster nasce com signup_enabled
            # false (conferido no 27zfm): ninguem registra um usuario local com
            # o nome de uma persona; as contas vem do Keycloak.
            signIn:
              resolvers:
                - resolver: usernameMatchingUserEntityName
EOF
_ok "app-config-rhdh-gitlab aplicado"

# ----- 5. plugins e ligacao no CR ------------------------------------------
# Mesmo motivo do setup-github.sh: o CR aceita UM dynamicPluginsConfigMapName,
# entao quem escreve a lista e o setup-plugins.sh. Ele detecta o
# rhdh-gitlab-secret criado acima e inclui o modulo de scaffolder do GitLab.
_log "habilitando os plugins (delegado ao setup-plugins.sh)..."
bash "${_here}/setup-plugins.sh" || _die "falha ao habilitar os plugins."

# ----- 6. registrar os templates, agora do GITLAB ---------------------------
# Eram lidos de uma URL do github.com, registrada pelo setup-github.sh. Com a
# integracao GitHub fora do portal, essa URL deixa de ser alcancavel -- e o
# 'Create' fica vazio, que e indistinguivel de "o template nunca existiu".
#
# O espelho e criado pelo scripts/gitlab-seed.sh. Se ele nao rodou, aqui nao ha
# o que registrar, e vale avisar em vez de registrar URL que devolve 404.
_ESP="rhcl/base/rhcl-connectivity-demo"
_esp_ok=1
curl -sf -o /dev/null -m 20 -H "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
  "https://${GITLAB_HOST}/api/v4/projects/$(printf '%s' "$_ESP" | sed 's|/|%2F|g')" 2>/dev/null || _esp_ok=0

if [[ $_esp_ok -eq 0 ]]; then
  _warn "espelho ${_ESP} ausente — os templates nao serao registrados" \
        "rode antes: bash scripts/gitlab-seed.sh"
  _tpl_urls=""
else
  _tpl_urls=""
  # A lista ERA literal, e o comentario aqui previa a falha que ela causaria:
  # template novo em rhdh/templates/, espelhado pelo seed, mas ausente da lista
  # nao aparece no Create -- e em silencio. Aconteceu duas vezes: o
  # adotar-amostra e o app-com-cadeia ficaram de fora ate 01/09, e o
  # api-com-cadeia (e8dd41b) nunca entrou. Nao ha lista literal que sobreviva a
  # um template novo, entao a lista virou uma leitura do proprio diretorio.
  _tpls="$(cd "${_here}/templates" 2>/dev/null && \
           for _d in */template.yaml; do printf '%s ' "${_d%/template.yaml}"; done)"
  if [[ -z "${_tpls// /}" ]]; then
    _die "nenhum template em ${_here}/templates -- o script roda de dentro do repo"
  fi
  for _t in ${_tpls}; do
    _tpl_urls="${_tpl_urls} https://${GITLAB_HOST}/${_ESP}/-/blob/main/rhdh/templates/${_t}/template.yaml"
    _log "software template: ${_t}"
  done
  _ok "$(printf '%s\n' ${_tpls} | wc -l | tr -d ' ') templates apontando para o GitLab"
fi

_log "habilitando o catalogo (delegado ao setup-catalog.sh)..."
TEMPLATE_LOCATION_URLS="${_tpl_urls}" \
  bash "${_here}/setup-catalog.sh" || _die "falha ao publicar o catalogo."

_ok "integracao GitLab ativa (https://${GITLAB_HOST})"
_log "os templates publicam em rhcl/apis; o ApplicationSet descobre pelo subgrupo"
