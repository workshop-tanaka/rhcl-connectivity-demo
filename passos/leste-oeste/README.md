# passos/leste-oeste

Os arquivos da parte "A borda não é a única fronteira" (2.1 do Módulo 2), na
ordem em que o guia os aplica. Todos são do Service Mesh, nenhum do
Connectivity Link -- e esse é o ponto da parte: a fronteira leste-oeste tem
outro dono. Nenhum precisa do hostname do cluster.

| arquivo | o que declara | o que muda |
| --- | --- | --- |
| `01-mtls-permissive.yaml` | a `PeerAuthentication` `travel-agency-mtls` em `PERMISSIVE` (o contraste) | a sonda sem sidecar completa a conexão e recebe `403` da `AuthorizationPolicy` |
| `02-mtls-strict.yaml` | a mesma, em `STRICT` -- o estado base | a sonda nem fala HTTP: `HTTP=000 exit=56` |
| `03-divisao-90-10.yaml` | o `VirtualService` `discounts` com 90/10 -- o estado base | antes dele (apagado), o Service faz round-robin, ~50/50 |
| `04-desafio-travels-tambem.yaml` | a `AuthorizationPolicy` `discounts-only-sellers` com o SA do `travels` a mais | o `travels` passa de `403` para `200` no `discounts` |

Aplicar: `oc apply -f passos/leste-oeste/<arquivo>`. Os arquivos 02 e 03 são
cópias de `base/mesh/`; desfazer tudo é devolver o estado base:
`oc apply -k base/mesh/` (ou `bash scripts/demo.sh mesh_base`, que não toca a
`AuthorizationPolicy` -- depois do desafio, use o `-k`).

No `cluster-27zfm`, em 2026-11-28: a sonda deu `HTTP=403 exit=0` em
`PERMISSIVE` e `HTTP=000 exit=56` em `STRICT`; sem o `VirtualService` o
`mesh-split` leu 39/61 em 79 chamadas, e com ele 89/11.
