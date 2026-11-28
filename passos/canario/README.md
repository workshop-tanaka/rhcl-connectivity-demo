# passos/canario

Os arquivos da parte "A promoção acontecendo, ao vivo" (2.2 do Módulo 2), na
ordem em que o guia os aplica. Todos são o mesmo `VirtualService` `discounts`
de `base/mesh/virtualservice-discounts.yaml`, mudando só os dois pesos;
`timeout` e `retries` não mudam. Nenhum precisa do hostname do cluster.

| arquivo | v1 / v2 | o que muda |
| --- | --- | --- |
| `01-v2-25.yaml` | 75 / 25 | a v2 sai dos 10% do estado base |
| `02-v2-50.yaml` | 50 / 50 | meio a meio -- decidido, não por round-robin |
| `03-v2-75.yaml` | 25 / 75 | a v2 vira maioria |
| `04-v2-100.yaml` | 0 / 100 | promoção completa; o pod da v1 continua `Running` |
| `05-desafio-rollback.yaml` | 100 / 0 | o rollback, pelo mesmo arquivo |

Aplicar: `oc apply -f passos/canario/<arquivo>`; conferir com
`bash scripts/traffic.sh mesh-split` (20 chamadas pela borda, e a divisão
lida no proxy de cada pod). Desfazer (voltar ao 90/10 que a parte 2.1 lê):
`oc apply -f base/mesh/virtualservice-discounts.yaml`.

O atalho que faz os cinco passos e volta sozinho é
`bash scripts/demo.sh canario`.
