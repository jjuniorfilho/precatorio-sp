-- =====================================================================================================
-- FOR-221 — PASSO 1 do runbook (o HUMANO executa, ANTES do 1_revoke_e_guards).
--
-- Grava app_metadata.role = 'crawler' no login dos workers (crawler@forjuris.com.br). Hoje o campo é nulo
-- (conferido em 2026-11-28: raw_app_meta_data = {"provider":"email","providers":["email"]}).
--
-- Por que antes: depois do 1_revoke_e_guards, as RPCs de fila exigem is_admin_or_crawler(). O claim só
-- aparece no JWT quando o worker RENOVA a sessão (supabase-js com autoRefreshToken renova sozinho antes de
-- expirar, ~1 h; restart do worker força na hora). Ver runbook (PR / .claude/sessions/for-221-*/runbook.md).
--
-- Alternativa equivalente pela Admin API (service_role):
--   curl -X PUT "$SUPABASE_URL/auth/v1/admin/users/<uuid-do-crawler>" \
--     -H "apikey: $SERVICE_ROLE" -H "Authorization: Bearer $SERVICE_ROLE" -H "Content-Type: application/json" \
--     -d '{"app_metadata":{"role":"crawler"}}'
--
-- ROLLBACK deste passo (só se necessário; o claim sozinho não muda nada enquanto o 1_ não estiver aplicado):
--   update auth.users set raw_app_meta_data = raw_app_meta_data - 'role' where email = 'crawler@forjuris.com.br';
-- =====================================================================================================

update auth.users
   set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"role":"crawler"}'::jsonb
 where email = 'crawler@forjuris.com.br';

-- Conferência (o SQL Editor mostra só este resultado): esperado 1 linha com role = crawler.
select email, raw_app_meta_data ->> 'role' as role, last_sign_in_at
  from auth.users
 order by email;
