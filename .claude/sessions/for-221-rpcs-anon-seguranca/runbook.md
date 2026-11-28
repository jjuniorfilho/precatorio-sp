# Runbook FOR-221 — aplicar em produção (HUMANO)

Nada disto foi executado pelo agente. A ORDEM importa: se o passo 3 vier antes de os workers terem o claim
`role=crawler` no token, as RPCs de fila respondem `42501 forbidden` e os workers param (nada é corrompido;
rollback no passo 5).

## 1. Gravar o papel do crawler
SQL Editor: `sql/2026-11-28_for221_0_crawler_app_metadata.sql`
(ou Admin API: `PUT /auth/v1/admin/users/<uuid>` com `{"app_metadata":{"role":"crawler"}}`).
Esperado: `crawler@forjuris.com.br | crawler`. Anote a hora (T1).
Confira também que **todo login humano que usa o /admin tem `role = admin`** (o gate do /admin no front só checa
`isAuthenticated`; sem o papel, toda tela passa a dar `forbidden`). A conferência do arquivo 0 lista todos; em
2026-11-28 eram 3 `admin` + o `crawler@`. E que todos os workers (VPS, Mac, Windows/`dist-pacotes`) usam
`ADMIN_EMAIL=crawler@forjuris.com.br` (ou `SUPABASE_SERVICE_ROLE_KEY`).

## 2. Workers renovarem o token
O worker (`worker-crawler/src/supabase.ts`) cria o client com `autoRefreshToken: true` quando roda sem
`SUPABASE_SERVICE_ROLE_KEY` (login `ADMIN_EMAIL=crawler@…` do `.env`/`.env.mac`). O supabase-js renova a sessão
sozinho antes de expirar (JWT ~1 h) e o token novo já vem com o claim. Ou seja: **espere ≥ 1 h depois de T1**, ou
force agora reiniciando cada worker:

| Onde | Como forçar |
|---|---|
| VPS | `pm2 restart precatorio-crawler` (se a VPS usar `SUPABASE_SERVICE_ROLE_KEY`, ela nem é afetada: `service_role` passa em todos os guards — não consegui conferir o `.env` da VPS) |
| Mac (launchd → `worker-crawler/infra/mac/rodar-worker.sh`) | `launchctl list \| grep -iE 'worker\|precatorio'` para achar o label; `launchctl kickstart -k gui/$(id -u)/<label>` |
| Windows (tarefa `precatorio-worker`) | `schtasks /End /TN precatorio-worker` e `schtasks /Run /TN precatorio-worker` |
| scripts avulsos (`status-quadro.mjs`, `backfill-oficio.ts`, `reclassify-oc.ts`, `import-depre-pdf.ts`) | fazem login a cada execução — nada a fazer |

Conferência (todas as sessões ativas do crawler renovadas depois de T1):
```sql
select s.id, s.updated_at, s.refreshed_at, s.user_agent
  from auth.sessions s join auth.users u on u.id = s.user_id
 where u.email = 'crawler@forjuris.com.br'
 order by s.updated_at desc;
```
E os workers continuam processando: `node worker-crawler/scripts/status-quadro.mjs` (ainda funciona antes do passo 3).

## 3. Aplicar
SQL Editor: `sql/2026-11-28_for221_1_revoke_e_guards.sql` (uma transação; idempotente).
- Esperado: NOTICE `FOR-221: ok — guard em 54 funções, 56 fechadas`.
- Se aparecer `fora da classificação (drift …)` ou `não existe mais em public`: alguém criou/apagou função desde
  2026-11-28. **Nada foi aplicado** (a transação foi desfeita). Classifique a função nova no bloco 3 do arquivo e rode de novo.
- Se aparecer `usada por view/policy/default/índice` ou `policy chama função a fechar`: idem, nada aplicado; reclassifique
  essa função como `admin`/`worker` (fica com authenticated + guard) ou ajuste o objeto dependente.

Efeito colateral conhecido: o default global faz com que funções criadas DEPOIS pelo `postgres` em **qualquer** schema
(inclusive por `CREATE/ALTER EXTENSION ... UPDATE`) nasçam sem `EXECUTE` para `PUBLIC`. Se uma extensão atualizada
parar de funcionar para `authenticated`, conceda o grant pontual.

## 4. Conferir (até ~15 min depois)
1. SQL Editor: `sql/2026-11-28_for221_2_teste_pos_aplicacao.sql` → a mensagem de ERRO é o relatório; o topo deve ser
   `FOR-221 TESTE: 0 falha(s)`. Também mostra execuções `failed` do pg_cron nos últimos 30 min.
2. `node worker-crawler/scripts/status-quadro.mjs` → `ultimo_job` de cada worker avançando, `processando` > 0.
3. pg_cron:
   ```sql
   select j.jobname, d.status, d.start_time, left(d.return_message, 120)
     from cron.job_run_details d join cron.job j using (jobid)
    where d.start_time > now() - interval '30 minutes'
    order by d.start_time desc;
   ```
4. /admin (logado como admin): processos, processo × incidente, detalhe do processo, coleta e gráficos, advogados,
   consulta OAB, leads (novo lead avulso).
5. Chave **anon** (prova externa, sem login):
   ```bash
   curl -s -X POST "$SUPABASE_URL/rest/v1/rpc/contar_processos_incidente" \
     -H "apikey: $ANON" -H "Authorization: Bearer $ANON" -H "Content-Type: application/json" -d '{"p_q":"00"}'
   # esperado: 401/403 com "permission denied for function contar_processos_incidente" (42501)
   ```

## 5. Rollback (se algo parar e renovar o token não resolver)
SQL Editor: `sql/2026-11-28_for221_9_rollback.sql` → restaura definições e ACLs exatas de antes (a conferência
final deve voltar 0 linhas). Atenção: volta o buraco de segurança junto. Rollback cirúrgico de uma função está no
cabeçalho do arquivo.
