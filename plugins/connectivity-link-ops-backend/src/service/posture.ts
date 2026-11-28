/**
 * A postura de conectividade de um componente do catálogo.
 *
 * Este arquivo é TypeScript puro: sem Kubernetes, sem Express, sem React. É de
 * propósito — a cadeia que ele percorre é a parte fácil de errar e a única que
 * dá para testar sem cluster.
 *
 *   Component ──(nome)──▶ backendRef ──▶ HTTPRoute ──(parentRef)──▶ Gateway
 *                                            │                        │
 *                                            └── policies da rota      └── policies do gateway
 *
 * As duas pontas importam. Uma policy anexada ao Gateway vale para TODA rota
 * que se pendure nele, então ignorá-la mostraria uma API "sem autenticação" que
 * na verdade está protegida uma camada acima — e é o erro que faz alguém
 * duplicar uma AuthPolicy que já existia.
 */

export interface K8sObject {
  kind?: string;
  metadata?: { name?: string; namespace?: string; labels?: Record<string, string> };
  spec?: any;
  /** Status de objeto do Kubernetes é aberto por natureza: uma policy carrega
   *  `conditions`, uma HTTPRoute carrega `parents`. Fechar a forma aqui só
   *  obrigaria a mentir com cast em quem lê a outra metade. */
  status?: {
    conditions?: Array<{ type?: string; status?: string }>;
    [k: string]: any;
  };
}

import { ValidadeCert, certificadoPara } from './certificados';

export type Concern = 'auth' | 'rateLimit' | 'tls' | 'dns';

/** Que preocupação cada tipo de policy atende. PlanPolicy fica fora: ela
 *  descreve planos comerciais, não postura de segurança da rota. */
export const CONCERN_BY_KIND: Record<string, Concern> = {
  AuthPolicy: 'auth',
  RateLimitPolicy: 'rateLimit',
  TokenRateLimitPolicy: 'rateLimit',
  TLSPolicy: 'tls',
  DNSPolicy: 'dns',
};

import { extrairLimites, Limite, ordenar } from './limits';

export interface AttachedPolicy {
  kind: string;
  name: string;
  namespace: string;
  /** Anexada à própria rota, ou herdada do Gateway em que ela se pendura. */
  scope: 'route' | 'gateway';
  enforced: boolean;
  /** O que ela impõe, quando impõe quantidade. Vazio para Auth, DNS e TLS —
   *  ausência de limite, e não ausência de dado. */
  limites: Limite[];
}

export interface ConcernResult {
  concern: Concern;
  policies: AttachedPolicy[];
  /**
   * `enforced`  — há policy e o cluster confirma que está valendo.
   * `attached`  — há policy, mas nenhuma com Enforced=True.
   * `none`      — não há policy. É uma resposta, não uma ausência de resposta.
   * `unknown`   — o tipo não pôde ser lido. É N/A, e nunca deve virar `none`.
   */
  status: 'enforced' | 'attached' | 'none' | 'unknown';
  /**
   * So no concern `tls`, e so quando ha certificado que cubra o hostname.
   *
   * Fica SEPARADO de `policies` de proposito: um certificado nao e uma policy
   * -- nao tem targetRef, nao entra na cadeia do GEP-713 e nao tem Enforced.
   * Misturar os dois faria o quadro de precedencia ganhar uma linha que nao
   * obedece a nenhuma das regras que ele existe para explicar.
   */
  certificado?: ValidadeCert;
}

export interface RouteRef {
  name: string;
  namespace: string;
  hostnames: string[];
}

export interface GatewayRef {
  name: string;
  namespace: string;
}

const isEnforced = (o: K8sObject): boolean =>
  (o.status?.conditions ?? []).some(
    c => c.type === 'Enforced' && c.status === 'True',
  );

const ref = (o: K8sObject) => ({
  name: o.metadata?.name ?? '',
  namespace: o.metadata?.namespace ?? '',
});

/**
 * A rota que serve este componente, no namespace dele. Três casamentos, nesta
 * ordem:
 *
 *   1. backendRef com o NOME do componente (um Service por app — o travel-agency);
 *   2. backendRef com o nome do componente e sufixo de versão, `<nome>-v1`,
 *      `<nome>-v2`... — o golden path aponta a HTTPRoute para um Service POR
 *      VERSÃO, porque o canário da borda é o peso dos backendRefs e o Gateway
 *      não lê VirtualService. Sem este caso o card dizia "Não exposta por um
 *      gateway" para todo serviço gerado pelo template (medido em 2026-11-28);
 *   3. o rótulo `app` da rota igual ao nome do componente — é o rótulo que o
 *      template põe na HTTPRoute justamente para o portal ligá-la ao componente.
 *
 * Resolver o label selector até o Service custaria mais uma leitura e um
 * informer, e fica para quando um caso real escapar dos três.
 */
export function findRouteForComponent(
  routes: K8sObject[],
  namespace: string,
  componentName: string,
): K8sObject | undefined {
  const noNs = routes.filter(r => r.metadata?.namespace === namespace);
  const porBackend = (casa: (nome: string) => boolean) =>
    noNs.find(r =>
      (r.spec?.rules ?? []).some((rule: any) =>
        (rule.backendRefs ?? []).some(
          (b: any) => typeof b?.name === 'string' && casa(b.name),
        ),
      ),
    );
  const porVersao = new RegExp(`^${escapeRegExp(componentName)}-v[0-9]+$`);
  return (
    porBackend(n => n === componentName) ??
    porBackend(n => porVersao.test(n)) ??
    noNs.find(r => r.metadata?.labels?.app === componentName)
  );
}

function escapeRegExp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/** O Gateway em que a rota se pendura. Sem `namespace` no parentRef, o padrão
 *  do Gateway API é o namespace da própria rota. */
export function findGatewayForRoute(route: K8sObject): GatewayRef | undefined {
  const parent = (route.spec?.parentRefs ?? []).find(
    (p: any) => !p.kind || p.kind === 'Gateway',
  );
  if (!parent?.name) return undefined;
  return {
    name: parent.name,
    namespace: parent.namespace ?? route.metadata?.namespace ?? '',
  };
}

const targets = (
  policy: K8sObject,
  kind: 'HTTPRoute' | 'Gateway',
  name: string,
  namespace: string,
): boolean => {
  const t = policy.spec?.targetRef;
  if (!t || t.kind !== kind || t.name !== name) return false;
  // Sem `namespace` no targetRef, a policy mira no próprio namespace dela.
  return (t.namespace ?? policy.metadata?.namespace) === namespace;
};

/**
 * Junta as policies que valem para esta rota, das duas pontas da cadeia.
 * `unreadableKinds` são os tipos que o cache não conseguiu ler — eles viram
 * `unknown`, e não `none`.
 */
export function computePosture(
  route: K8sObject,
  gateway: GatewayRef | undefined,
  policiesByKind: Record<string, K8sObject[]>,
  unreadableKinds: string[] = [],
  /** Certificates do cert-manager. Vazio = nao lidos ou inexistentes. */
  certificates: K8sObject[] = [],
  agora: Date = new Date(),
): ConcernResult[] {
  const routeRef = ref(route);
  const found: Record<Concern, AttachedPolicy[]> = {
    auth: [], rateLimit: [], tls: [], dns: [],
  };

  for (const [kind, list] of Object.entries(policiesByKind)) {
    const concern = CONCERN_BY_KIND[kind];
    if (!concern) continue;

    for (const p of list) {
      const onRoute = targets(p, 'HTTPRoute', routeRef.name, routeRef.namespace);
      const onGateway =
        !!gateway && targets(p, 'Gateway', gateway.name, gateway.namespace);
      if (!onRoute && !onGateway) continue;

      found[concern].push({
        kind,
        ...ref(p),
        scope: onRoute ? 'route' : 'gateway',
        enforced: isEnforced(p),
        limites: ordenar(extrairLimites({ ...p, kind })),
      });
    }
  }

  const unknown = new Set(
    unreadableKinds.map(k => CONCERN_BY_KIND[k]).filter(Boolean),
  );

  return (Object.keys(found) as Concern[]).map(concern => {
    const policies = found[concern];
    let status: ConcernResult['status'];
    if (policies.some(p => p.enforced)) status = 'enforced';
    else if (policies.length) status = 'attached';
    else if (unknown.has(concern)) status = 'unknown';
    else status = 'none';

    if (concern !== 'tls') return { concern, policies, status };

    // O certificado responde mesmo SEM TLSPolicy -- e o caso desta demo, em que
    // o Gateway termina TLS com um Secret copiado e nao ha policy nenhuma. A
    // linha deixa de dizer so 'sem policy' e passa a dizer ate quando o TLS que
    // esta no ar vale.
    const certificado = certificadoPara(
      route.spec?.hostnames ?? [],
      certificates,
      agora,
    );
    return certificado
      ? { concern, policies, status, certificado }
      : { concern, policies, status };
  });
}

export function routeRefOf(route: K8sObject): RouteRef {
  return { ...ref(route), hostnames: route.spec?.hostnames ?? [] };
}
