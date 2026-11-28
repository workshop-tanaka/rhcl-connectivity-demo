# passos/resiliencia

Os arquivos da parte "Circuit breaker" (2.3 do Módulo 2). Os dois sobrepõem a
`DestinationRule` `discounts` de `base/mesh/destinationrule-discounts.yaml`,
que não tem `trafficPolicy`; são temporários e **não** entram em
`kustomization.yaml` nenhum. Nenhum precisa do hostname do cluster.

| arquivo | o que declara | o que muda |
| --- | --- | --- |
| `01-circuit-breaker.yaml` | `connectionPool` de uma conexão e uma pendente + `outlierDetection` que ejeta ao primeiro `5xx` (o mesmo de `platform-reference/mesh/`) | 40 chamadas concorrentes do `cars` ao `discounts` produzem `503` com a flag `UO`; com os pods sãos não há `5xx` do destino e a flag `UH` não aparece |
| `02-desafio-so-ejecao.yaml` | só o `outlierDetection` | a mesma rajada passa inteira (40 × `200`): sem fila curta ninguém produz o erro que a ejeção espera |

Os números são absurdos de propósito: é o que faz o circuit breaker abrir no
tempo de um exercício. A flag lê-se direto no proxy do `cars`
(`pilot-agent request GET stats/prometheus`), sem esperar a coleta.

No `cluster-27zfm`, em 2026-11-28: 20 em sequência → 20 × `200`; com o
passo 1, 40 concorrentes → 30 × `503 UO` e nenhum `UH` (três rajadas); com o
desafio, 40 × `200`.

Aplicar: `oc apply -f passos/resiliencia/<arquivo>`. Desfazer:
`oc apply -f base/mesh/destinationrule-discounts.yaml` -- a ejeção expira
sozinha em 30 s.
