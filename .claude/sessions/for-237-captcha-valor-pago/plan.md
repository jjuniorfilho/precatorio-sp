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

## FASE 3 [Completada ✅]

Garantias e PR.

### Comentários:
- code-reviewer independente: sem achado na linha vermelha (`captcha-dict.ts` conferido byte-a-byte
  contra `/usr/share/dict/words` filtrado — 0 diferença, nenhum hash/MD5/jcap no código). 2 achados
  médios corrigidos antes do PR:
  1. **Modo degradado mais lento que o antigo + segurava a fila:** quando o sinal do cliente não dá
     pra ler (`sinalIlegivel`), o teto de tentativas agora cai pra 4 (era o default antigo) em vez
     de continuar tentando 8 no modo lento (~25-27s cada) — evita ~3,5min segurando
     `comFilaPlaywright`. Logado como passo `info` no `pagamentos_consultas_log`.
  2. **Palpite vazio podia vencer a votação** (`votoMaisComum(["", "", "story"])` dava `""`):
     `votoMaisComum` agora ignora leituras vazias antes de votar.
  - Também corrigidos (baixos, mas baratos): `Promise.all` → `Promise.allSettled` em `solveCaptcha`
    (1 variante falhando não derruba a tentativa inteira); distância máxima aceita no dicionário
    agora escala com o tamanho do palpite (`<=1` até 5 letras, `<=2` acima) — corrige "ab"→"abac";
    limpa `ValidationResult` da tentativa anterior antes de preencher o palpite novo (evita ler um
    valor velho por uma corrida); comentário de performance do dicionário corrigido (varre sim as
    ~75 mil palavras de 4-8 letras dentro da janela, ~10ms, não é "não varre o dicionário inteiro").
  - Testes novos: vazio nas 3 funções puras, string >8 letras, palavra curta, lista vazia.
  - `pagamentos-progresso.test.ts`: o teste que casa a fonte de `pagamentos-tjsp.ts` por regex
    (`const ok = await tentarBusca(`) foi ajustado pro novo retorno desestruturado.
- Suíte rodada 5× seguidas depois dos ajustes: 235 pass / 0 fail / 11 skipped em todas (a 1 falha
  isolada que o revisor viu numa rodada foi outro teste, pré-existente e intermitente, de timestamp
  — não reproduziu em nenhuma das minhas rodadas).
- Validado ao vivo de novo depois dos ajustes (2 consultas reais, 1 e 4 tentativas, ~10-13s cada).
