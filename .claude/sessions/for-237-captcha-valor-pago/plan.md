# FOR-237 — captcha do valor pago: retry rápido + OCR mais robusto

Se você está trabalhando nesta feature, certifique-se de atualizar este arquivo plan.md conforme progride.

## FASE 1 [Completada ✅]

Investigação ao vivo (autorizada, só leitura) + OCR melhorado.

### Comentários:
- A hipótese original da FOR-102 (`GXState.CAPTCHA1_Validationresult`) não se confirmou num teste ao
  vivo (nem com um palpite certo, confirmado por MD5 público, o campo mudava). O sinal real é
  `gx.getObj('', false).getUserControl('CAPTCHA1Container').ValidationResult`, atualizado só com JS
  no cliente (0 chamadas de rede no blur, confirmado capturando tráfego).
- OCR: benchmark offline contra 30 imagens reais (conferido por MD5 público, nunca usado como tabela
  de respostas) — 3 variantes de pré-processamento + votação + dicionário geral de inglês: ~73% de
  acerto por imagem, ante ~50-67% do pipeline original. Porta TS (`captcha.ts`) confere exatamente
  os mesmos 73% contra a mesma amostra.
- Usuário recusou, em qualquer papel (inclusive fallback), montar uma tabela imagem→resposta das 191
  imagens fixas do captcha — não implementado.

## FASE 2 [Completada ✅]

`tentarBusca` lê o sinal antes de submeter; `maxTentativas` 4→8; testes ajustados/novos.

### Comentários:
- `npm run build` / `npm run typecheck` / `npm test` limpos (228 pass, 0 fail, 11 skipped — iguais
  aos que já eram skipped antes).
- Validado ao vivo (autorizado), de ponta a ponta, 3 consultas reais via `consultarPagamentos`
  (sem persistir): uma precisou de 6 tentativas (o código antigo, teto 4, teria falhado) e terminou
  em ~19s total; as outras duas em ~11-12s com 2 tentativas.
- Scripts de diagnóstico/benchmark (download de imagens, leitura do `jcap.js` público só pra
  conferir e-mail score, scripts `verify_signal*`/`e2e_check`/`rescore`) ficaram só no scratchpad da
  sessão — não comitados no repo (nada de tabela de respostas nem de script que dependa dela).

## FASE 3 [Em Progresso ⏰]

Garantias e PR.
