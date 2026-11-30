# Architecture: FOR-237

```mermaid
flowchart LR
  subgraph Antes
    A1[fill cfield + blur] --> A2[clica Pesquisar] --> A3{navega pra resultado?<br/>até 25s}
    A3 -->|não| A4[pede imagem nova] --> A1
    A3 -->|sim| A5[ok]
  end
  subgraph Depois
    B1[fill cfield + blur] --> B2["lê ValidationResult<br/>no cliente (~sem custo)"]
    B2 -->|certo| B3[clica Pesquisar] --> B4[navega pra resultado]
    B2 -->|errado| B5["pede imagem nova (~62ms)"] --> B1
    B2 -->|não deu pra ler| B3
  end
```

## Componentes

| Arquivo | Mudança |
|---|---|
| `captcha.ts` | `solveCaptcha` roda 3 pré-processamentos em paralelo, vota, ajusta pro dicionário |
| `captcha-dict.ts` | novo — dicionário geral de inglês (string única, 581KB), gerado uma vez |
| `captcha.test.ts` | novo — testes das peças puras (`levenshtein`, `ajustarParaDicionario`, `votoMaisComum`) |
| `pagamentos-tjsp.ts` | `tentarBusca` lê o sinal do cliente antes de submeter; `lerValidacaoCaptchaNoCliente` novo; `maxTentativas` default 4→8 (2 pontos) |
| `pagamentos-tjsp.test.ts` | ajustado o teste que fixava o default em 4 |

## Decisões

- **Dicionário geral, não tabela de respostas do captcha** (decisão do usuário): `/usr/share/dict/words`
  filtrado a palavras de 4-8 letras minúsculas — é conhecimento geral de inglês, igual a qualquer
  corretor ortográfico; não embute nada específico do TJSP. Ficou claro no comentário do arquivo e no
  cabeçalho gerado.
- **3 variantes de pré-processamento (não 5):** medidas as 5 do benchmark; as 2 piores (median blur,
  gaussian blur) pioravam a votação por maioria quando incluídas — descartadas.
- **Vota primeiro, ajusta o vencedor pro dicionário depois** (não o inverso): medido — ajustar CADA
  variante antes de votar deu pior resultado (70% vs 73%) nos 30 exemplos reais.
- **`ValidationResult` no objeto de controle, não `GXState`:** achado ao vivo (ver context.md) —
  a hipótese original (campo do formulário) não se confirmou; o sinal real é client-only, sem rede.
- **Fallback gracioso quando o sinal não dá pra ler** (`null`): se o TJSP mudar a página e o objeto
  `gx`/`CAPTCHA1Container` sumir ou mudar de forma, o código volta ao comportamento antigo (submete e
  descobre pela navegação) em vez de quebrar silenciosamente ou travar em loop.
- **`globalThis` em vez de `window`** dentro do `page.evaluate`: evita adicionar a lib "DOM" ao
  tsconfig do projeto (que hoje é só `ES2022`, de propósito, sem tipos de browser).
- **Teto de tentativas 4→8:** cada tentativa errada caiu de ~25-27s pra ~1s; 8 tentativas cabem com
  folga no orçamento de tempo que antes 4 tentativas lentas já esgotavam.

## Trade-offs

- OCR agora roda 3× convert + 3× tesseract por imagem (antes 1×) — mais CPU por tentativa, mas cada
  tentativa é muito mais rápida no total (a espera de rede/navegação dominava antes, não o OCR).
- `captcha-dict.ts` adiciona 581KB ao bundle do worker — aceitável (é só texto, carregado uma vez,
  sem custo de rede; o resto do worker já lida com arquivos bem maiores, ex. PDFs do DEPRE).

## Consequências adversas

- Se o TJSP mudar a página (nome do controle, formato do captcha) o fast-path para de funcionar
  silenciosamente (cai pro fallback antigo) — sem alarme automático. Aceitável: o teste pós-mudança
  seria o mesmo "ficou lento de novo" que motivou esta issue, visível no mesmo log
  (`pagamentos_consultas_log`) que já motivou o diagnóstico original.

## Arquivos

`worker-crawler/src/{captcha.ts,captcha-dict.ts,captcha.test.ts,pagamentos-tjsp.ts,pagamentos-tjsp.test.ts}`

---

## ✅ Verificação de Consistência

**Data**: 2026-11-30 · **Status**: ✅ APROVADO

- [x] context.md e architecture.md consistentes (mesmo diagnóstico, mesma decisão do usuário, mesma
  descoberta ao vivo, mesmos números)
- [x] Conforme a FOR-237 (escopo e "fora do escopo" respeitados — tabela de respostas não implementada)
- [x] Conforme as regras do projeto: sem binário novo (convert/tesseract já eram dependência), sem
  mudança de contrato externo (`solveCaptcha`/`consultarPagamentos` mantêm assinatura — só o default
  de `maxTentativas` muda, documentado e coberto por teste)
