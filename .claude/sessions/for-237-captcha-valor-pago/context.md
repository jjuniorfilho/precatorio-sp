# Context: FOR-237 — captcha do valor pago (TJSP): retry rápido + OCR mais robusto

Issue: https://linear.app/forjuris/issue/FOR-237 · Branch `fleet/for-237-captcha-valor-pago`

## Problema (diagnóstico, `pagamentos_consultas_log`, 2026-11-30)

| resultado | etapa | n | tentativas (média) | duração (média) |
|---|---|---|---|---|
| falha | busca (captcha) | 7 | 4.0 | ~110s |

`worker-crawler/src/captcha.ts` acertava ~50-67% por imagem (1 pré-processamento, 1 leitura).
`worker-crawler/src/pagamentos-tjsp.ts` (`tentarBusca`) não sabia se o captcha estava certo antes de
clicar em "Pesquisar": submetia e só descobria pela navegação, com até 25s de timeout por tentativa
errada. Com `maxTentativas = 4`, esgotava rápido.

## Decisões do usuário (2026-11-30)

- **Aceito:** retry rápido (ler o sinal de validação do captcha antes de submeter) + OCR mais
  robusto (várias leituras + dicionário).
- **Recusado, em qualquer forma (primário ou fallback):** montar uma tabela imagem→resposta das 191
  imagens fixas do captcha (as respostas corretas estão expostas em MD5 num script público do site,
  achado da investigação FOR-102). Decorar as respostas que o site usa pra validar o captcha é
  contornar a proteção, não resolvê-la. Não implementar isso.
- Autorizada, explicitamente e por partes, uma investigação ao vivo (só leitura, nunca forjando um
  palpite) pra confirmar onde o captcha expõe o resultado da validação no cliente.

## O que a investigação ao vivo confirmou (só leitura, autorizada)

A hipótese original da FOR-102 (`GXState.CAPTCHA1_Validationresult`, no formulário) **não se
confirmou**: mesmo um palpite certo (confirmado por MD5 público) não mudava aquele campo — ele fica
parado, provavelmente só reflete o snapshot do carregamento da página, nunca é atualizado pelo
cliente.

O sinal real: o atributo `onblur` do campo `cfield` chama
`gx.getObj('', false).getUserControl('CAPTCHA1Container').CaptchaValidation(hash)` — **0 chamadas de
rede** disparadas (confirmado capturando o tráfego) — e grava o resultado (0/1) no **próprio objeto
de controle do GeneXus**, em `.ValidationResult`. Confirmado nos dois sentidos: errado → `0`; um
palpite CONFIRMADO certo (por MD5 público, só pra garantir que o teste era válido) → `1`. O reload da
imagem ("Nova Imagem") levou ~62ms medido ao vivo.

## Meta

Captcha errado custa ~1s (recarregar + tentar de novo), não ~25-27s. OCR acerta mais por imagem.

## Estratégia

1. `captcha.ts`: 3 variantes de pré-processamento (ImageMagick) + 3 leituras (Tesseract) + votação +
   ajuste pra palavra mais próxima de um dicionário GERAL de inglês (`/usr/share/dict/words`, não
   tem nada a ver com o captcha do TJSP — é o mesmo tipo de corretor ortográfico de qualquer OCR).
   Medido contra 30 imagens reais (MD5 público só pra conferir, nunca usado em produção): ~73% de
   acerto por imagem, ante ~50-67% do pipeline antigo.
2. `pagamentos-tjsp.ts`: `tentarBusca` lê `ValidationResult` do controle **antes** de clicar em
   "Pesquisar"; se sabe que está errado, nem submete — pede outra imagem e tenta de novo. Se o sinal
   não der pra ler (ex.: TJSP mudar a página), cai pro comportamento antigo (submete e descobre pela
   navegação) — nunca trava.
3. `maxTentativas` default sobe de 4 pra 8 (agora cabe no orçamento de tempo).

## Validação

- `captcha.test.ts`: as peças puras novas (`levenshtein`, `ajustarParaDicionario`, `votoMaisComum`).
- `pagamentos-tjsp.test.ts`: ajustado o default esperado (4→8); demais testes (que mockam
  `deps.consultar`, não tocam Playwright) continuam intactos.
- `tentarBusca`/`consultarInterno` não têm teste automatizado (nunca tiveram — dependem do portal
  real; mesma categoria de `solveCaptcha`). Validado ao vivo, autorizado: 3 consultas reais de ponta
  a ponta contra DEPREs reais (sem persistir no banco), incluindo uma que precisou de 6 tentativas
  (o código antigo, com teto de 4, teria falhado) e terminou em ~19s — bem dentro do orçamento.

## Dependências / limitações

- Deploy: scp de `worker-crawler/src/*` pra VPS + `npm run build` + `pm2 restart precatorio-crawler`.
- `captcha-dict.ts` (581KB, 1 string) é gerado uma vez a partir do dicionário do sistema; comitado,
  não precisa regenerar no deploy.
