// FOR-102 — Navegação do portal TJSP "Pagamentos Precatórios" (pesquisainternetv2.aspx),
// busca por processo_depre (.0500), via Playwright.
//
// Por que Playwright (e não HTTP puro, como o e-SAJ em esaj.ts): esse portal é uma
// aplicação GeneXus (ASP.NET + AJAX próprio, sessão/estado bem mais complexos que os
// forms Struts do e-SAJ). Tentativas de replicar o protocolo AJAX via undici bateram em
// HTTP 440 "Session timeout" de forma consistente — ver plan.md da sessão FOR-102 (Fase 3).
//
// Fluxo real (confirmado ao vivo, inclusive por captura de navegador do usuário):
// webmenupesquisa.aspx → token de "Pagamentos Precatórios" → pesquisainternetv2.aspx
// (busca por Processo DEPRE + captcha) → grade de resultado (status já visível) → clicar
// no ícone "Selecionar" da linha abre uma ABA NOVA com um PDF gerado sob demanda
// (arelpesquisainternetprecatorio.aspx) contendo a seção "Pagamentos do Processo"
// (Data | Valor R$ | Tipo) quando há pagamentos.
//
// Concorrência: a VPS tem só 1 vCPU / ~2GB livres, compartilhada com outros serviços em
// produção (comunica-web-api, comunica-saas-api, o próprio precatorio-crawler). Rodar
// múltiplos Chromiums em paralelo arrisca derrubar a VPS inteira — por isso todo acesso
// a este módulo passa pela fila de concorrência-1 em `fila.ts`.
import { chromium, type Browser, type BrowserContext, type Page } from "playwright";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { solveCaptcha } from "./captcha.js";
import { comFilaPlaywright } from "./fila.js";
import { upsertPagamentos, marcarPagamentosConsultado, registrarConsultaPagamento, registrarProgressoPagamento } from "./supabase.js";
import { criarReporter, type ProgressoReporter } from "./pagamentos-progresso.js";
import { classificarHtml, type ResultadoConsulta } from "./pagamentos-classificar.js";
import { PassosCollector, ConsultaPagamentoErro, type Etapa, type Passo } from "./pagamentos-passos.js";
import { classificarErro, type ErroCategoria } from "./erro-categoria.js";

export { classificarHtml } from "./pagamentos-classificar.js";
export type { ResultadoConsulta } from "./pagamentos-classificar.js";
export { PassosCollector, ConsultaPagamentoErro } from "./pagamentos-passos.js";

const execFileAsync = promisify(execFile);
const BASE = "https://www.tjsp.jus.br/cac/scp";
const RESULTADO_RE = /pesquisainternetnumanoep\.aspx/;

export type OrigemConsulta = "manual" | "busca_publica" | "crawler";
export const ORIGENS_CONSULTA: readonly OrigemConsulta[] = ["manual", "busca_publica", "crawler"];
/** FOR-173: só o disparo manual do admin publica progresso (a barra do "Novo lead avulso"). Crawler e busca
 * pública não precisam e só gerariam escritas inúteis em `pagamentos_consultas_progresso`. */
export const ORIGENS_COM_PROGRESSO: readonly OrigemConsulta[] = ["manual"];

export interface Pagamento {
  data: string | null; // ISO (YYYY-MM-DD) quando possível
  valorCentavos: number;
  tipo: string | null;
}

export interface ConsultaPagamento {
  /** Compat (edge buscar-precatorio): true só quando `resultado === 'encontrado'`. */
  encontrado: boolean;
  /** FOR-171: encontrado | nao_consta (portal respondeu que não consta — válido) | falha (lança erro). */
  resultado: ResultadoConsulta;
  situacao: string | null; // texto da grade, ex. "Pendente de Pagamento"
  pagamentos: Pagamento[]; // linhas do PDF "Pagamentos do Processo" (pode ser vazia)
  /** ISO do fim da consulta (horário do servidor do worker). */
  consultadoEm: string;
  /** "Data da Consulta" mostrada pelo portal (texto), quando disponível. */
  dataConsultaPortal: string | null;
  tentativas: number;
}

/** Consulta a situação/pagamentos de um processo_depre (.0500). Serializado (fila, 1 por vez).
 * Lança `ConsultaPagamentoErro` (com a etapa) em caso de falha/instabilidade. */
export async function consultarPagamentos(
  processoDepre: string,
  // FOR-237: subiu de 4 pra 8 — ficou barato (ver tentarBusca: só submete quando o captcha já foi
  // confirmado certo no cliente; errar custa ~1s de recarregar a imagem, não mais ~25s de navegação).
  maxTentativas = 8,
  passos: PassosCollector = new PassosCollector(),
): Promise<ConsultaPagamento> {
  return comFilaPlaywright(() => {
    passos.iniciar(); // FOR-173: a vez na fila chegou (na_fila → em_andamento); não vira passo do log
    return consultarInterno(processoDepre, maxTentativas, passos);
  });
}

/** Dependências injetáveis (testes) de consultarEPersistirPagamentos. */
export interface DepsPersistencia {
  consultar: (processoDepre: string, maxTentativas: number, passos: PassosCollector) => Promise<ConsultaPagamento>;
  upsert: typeof upsertPagamentos;
  marcar: typeof marcarPagamentosConsultado;
  registrar: typeof registrarConsultaPagamento;
  /** FOR-173: fábrica do reporter de progresso. Opcional: sem ela (ex.: testes antigos) não há progresso. */
  progresso?: (args: { processoDepre: string; origem: OrigemConsulta; maxTentativas: number }) => ProgressoReporter;
}
const depsPadrao: DepsPersistencia = {
  consultar: consultarPagamentos,
  upsert: upsertPagamentos,
  marcar: marcarPagamentosConsultado,
  registrar: registrarConsultaPagamento,
  progresso: (a) => criarReporter({ ...a, registrar: registrarProgressoPagamento }),
};

export function origemValida(v: unknown): v is OrigemConsulta {
  return typeof v === "string" && (ORIGENS_CONSULTA as readonly string[]).includes(v);
}

export interface OpcoesConsultaPersistida {
  origem?: OrigemConsulta;
  maxTentativas?: number;
}

/** Consulta e já persiste no Supabase (upsert dos pagamentos + marca `pagamentos_consultado_em`).
 * FOR-171: `encontrado` E `nao_consta` marcam consultado (o portal respondeu — ausência é resultado
 * válido); `falha` NUNCA marca. Toda consulta (inclusive falha) é registrada em
 * `pagamentos_consultas_log`, em best-effort (erro ao gravar o log não derruba a consulta).
 * É esta a função que o endpoint HTTP deve chamar, não `consultarPagamentos` diretamente. */
export async function consultarEPersistirPagamentos(
  processoDepre: string,
  opcoes: OpcoesConsultaPersistida | number = {},
  deps: DepsPersistencia = depsPadrao,
): Promise<ConsultaPagamento> {
  // FOR-237: default subiu de 4 pra 8 junto com consultarPagamentos (mesmo motivo).
  const { origem = "manual", maxTentativas = 8 } = typeof opcoes === "number" ? { maxTentativas: opcoes } : opcoes;
  const passos = new PassosCollector();
  const iniciadaEm = new Date();
  let consulta: ConsultaPagamento | null = null;
  let erro: unknown = null;

  // FOR-173: progresso incremental (só origem manual). `na_fila` nasce ANTES de deps.consultar, que é quem
  // entra na fila do Playwright. Qualquer falha do reporter é engolida por ele: nunca afeta a consulta.
  let reporter: ProgressoReporter | null = null;
  try {
    reporter = ORIGENS_COM_PROGRESSO.includes(origem) ? deps.progresso?.({ processoDepre, origem, maxTentativas }) ?? null : null;
    reporter?.ligar(passos);
    reporter?.naFila();
  } catch (e) {
    console.error(`[pagamentos] progresso desligado (${processoDepre}):`, e);
    reporter = null; // progresso é auxiliar: jamais derruba a consulta
  }

  try {
    consulta = await deps.consultar(processoDepre, maxTentativas, passos);
    try {
      // encontrado E nao_consta marcam consultado (resultado válido); `falha` já lançou acima.
      await deps.upsert(processoDepre, consulta.pagamentos);
      await deps.marcar(processoDepre);
      passos.passo("persistir", "ok", `${consulta.pagamentos.length} pagamento(s); marcado como consultado`);
    } catch (e) {
      // Mensagem crua do banco só no console (o log é lido pelo admin anônimo via RPC).
      console.error(`[pagamentos] persistência falhou (${processoDepre}):`, e);
      passos.passo("persistir", "erro", "falha ao gravar o resultado no banco");
      // "outro": bug interno de gravação no banco, não uma das 6 categorias externas
      // (captcha/timeout/rate_limit/site_indisponivel/bloqueio_suspeito/cnj_nao_encontrado).
      throw new ConsultaPagamentoErro("persistência falhou (falha ao gravar o resultado no banco)", "persistir", passos, "outro");
    }
  } catch (e) {
    erro = e;
  }

  const etapaFalha = erro ? (erro instanceof ConsultaPagamentoErro ? erro.etapa : "desconhecida") : null;
  // FOR-198: espelha etapaFalha — erros não-ConsultaPagamentoErro (ex.: o próprio
  // deps.consultar lançando algo fora do padrão) ainda passam por classificarErro, sem opts
  // (sem contexto extra disponível aqui fora do catch-all de consultarInterno).
  const categoriaFalha: ErroCategoria | null = erro
    ? erro instanceof ConsultaPagamentoErro ? erro.categoria : classificarErro(erro)
    : null;

  // FOR-173: estado final ANTES do log e drenado (com teto), para nenhum passo atrasado sobrescrevê-lo.
  if (reporter) {
    try {
      // Mesma regra do log FOR-171 (`resultado: erro ? "falha" : consulta.resultado`): um resultado "falha" que
      // chegue sem lançar também é falha no progresso (nunca `concluida` com resultado "falha").
      const final = erro ? "falha" : consulta!.resultado;
      if (final === "falha") reporter.falhar(etapaFalha);
      else reporter.concluir(final);
      await reporter.drenar();
    } catch (e) {
      console.error(`[pagamentos] estado final do progresso não gravado (${processoDepre}):`, e);
    }
  }

  await deps.registrar({
    processoDepre,
    iniciadaEm,
    finalizadaEm: new Date(),
    origem,
    resultado: erro ? "falha" : consulta!.resultado,
    tentativas: passos.tentativas,
    situacao: consulta?.situacao ?? null,
    qtdPagamentos: consulta?.pagamentos.length ?? null,
    dataConsultaPortal: consulta?.dataConsultaPortal ?? null,
    erro: erro ? String(erro instanceof Error ? erro.message : erro) : null,
    etapaFalha,
    categoriaFalha,
    passos: passos.passos as Passo[],
  }).catch((e) => console.error(`[pagamentos] log da consulta não gravado (${processoDepre}):`, e));

  if (erro) throw erro;
  return consulta!;
}

async function consultarInterno(
  processoDepre: string,
  maxTentativas: number,
  passos: PassosCollector,
): Promise<ConsultaPagamento> {
  let etapa: Etapa = "abrir_portal";
  // --disable-dev-shm-usage: VPS com pouca memória (1 vCPU/~2GB, compartilhada — ver
  // comentário no topo do arquivo) tem /dev/shm pequeno demais pro Chromium default, o que
  // derruba o processo no meio de uma tentativa ("Target page, context or browser has been
  // closed", visto em produção). --no-sandbox: necessário rodando como root na VPS.
  let browser: Browser | null = null;
  try {
    browser = await chromium.launch({
      headless: true,
      args: ["--disable-dev-shm-usage", "--no-sandbox"],
    });
    const context = await browser.newContext({ acceptDownloads: true });
    const page = await context.newPage();

    // 1) Menu público (sem login) → link assinado por sessão de "Pagamentos Precatórios".
    await page.goto(`${BASE}/webmenupesquisa.aspx`, { waitUntil: "domcontentloaded" });
    passos.passo("abrir_portal", "ok", "Abriu o portal TJSP (Pagamentos Precatórios)");
    etapa = "obter_link";
    const link = await page.locator("#LBLPAGAMENTOSV2 a").getAttribute("href");
    if (!link) throw new Error("link de Pagamentos Precatórios não encontrado no menu");
    passos.passo("obter_link", "ok");
    etapa = "abrir_pesquisa";
    await page.goto(`${BASE}/${link}`, { waitUntil: "networkidle" });
    passos.passo("abrir_pesquisa", "ok", "Abriu a pesquisa por Processo DEPRE");

    etapa = "busca";
    // FOR-237: se o sinal de validação do cliente parar de responder (TJSP mudou a página, ou
    // qualquer outro motivo), tentarBusca cai pro modo antigo — submete e espera a navegação,
    // ~25-27s por tentativa errada em vez de ~1s. Com maxTentativas=8 isso chegaria a ~3,5min
    // segurando a fila do Playwright (achado da revisão). Detectado 1x, reduz o teto pras
    // tentativas restantes pro valor antigo (4) em vez de continuar tentando 8 no modo lento.
    let tetoEfetivo = maxTentativas;
    for (let tentativa = 1; tentativa <= tetoEfetivo; tentativa++) {
      if (RESULTADO_RE.test(page.url())) break; // busca de uma tentativa anterior já completou
      passos.tentativa(tentativa); // FOR-173: atribui `tentativas` e notifica o progresso (não acrescenta passo)
      const { ok, sinalIlegivel } = await tentarBusca(page, processoDepre);
      if (sinalIlegivel && tetoEfetivo > 4) {
        tetoEfetivo = Math.max(tentativa, 4);
        passos.passo("busca", "info", "sinal de validação do captcha ilegível no cliente — caindo pro modo lento (teto reduzido)");
      }
      passos.passo("busca", ok ? "ok" : "info", ok ? `Tentativa ${tentativa}: busca executada` : `Tentativa ${tentativa}: captcha rejeitado ou sem resultado`);
      if (ok) break;
      if (tentativa === tetoEfetivo) {
        passos.passo("busca", "erro", `captcha não resolvido após ${tentativa} tentativas`);
        throw new Error(`consultarPagamentos: captcha não resolvido após ${tentativa} tentativas`);
      }
      // pede captcha novo (é de graça, ~60ms medido ao vivo — FOR-237) e espera assentar antes da
      // próxima tentativa, pra não cair no meio de um form temporariamente desabilitado.
      await page.locator("#CAPTCHA1Container a").click().catch(() => {});
      await page.waitForLoadState("networkidle").catch(() => {});
      await page.waitForTimeout(500);
    }
    if (passos.tentativas === 0) passos.tentativas = 1;
    passos.passo("resultado_carregou", "ok", "Página de resultado carregou");

    etapa = "ler_resultado";
    const cls = await lerResultado(page);
    if (cls.resultado === "falha") {
      passos.passo("ler_resultado", "erro", cls.motivo);
      throw new Error(`resposta do portal não reconhecida: ${cls.motivo}`);
    }
    passos.passo("ler_resultado", "ok", cls.motivo);

    let pagamentos: Pagamento[] = [];
    if (cls.resultado === "encontrado") {
      etapa = "extrair_pagamentos";
      pagamentos = await abrirRelatorioEExtrairPagamentos(context, page);
      passos.passo("extrair_pagamentos", "ok", `${pagamentos.length} pagamento(s) no relatório`);
    }
    return {
      encontrado: cls.resultado === "encontrado",
      resultado: cls.resultado,
      situacao: cls.situacao,
      pagamentos,
      consultadoEm: new Date().toISOString(),
      dataConsultaPortal: cls.dataConsultaPortal,
      tentativas: passos.tentativas,
    };
  } catch (e) {
    if (e instanceof ConsultaPagamentoErro) throw e;
    const msg = e instanceof Error ? e.message : String(e);
    if (!passos.passos.some((p) => p.etapa === etapa && p.status === "erro")) {
      passos.passo(etapa, "erro", msg);
    }
    // FOR-198: ponto único de classificação deste fluxo — qualquer Error não-ConsultaPagamentoErro
    // passa por aqui. "conteudoInesperado": o portal respondeu (200 OK) mas sem o conteúdo
    // esperado — as 2 mensagens ambíguas conhecidas (decisão #2: heurística, exposta com aviso
    // de incerteza, nunca escondida em "outro"). Demais categorias (captcha/timeout/
    // site_indisponivel/rate_limit) vêm do fallback por regex em classificarErro.
    const conteudoInesperado = /não encontrado no menu|portal não reconhecida/i.test(msg);
    throw new ConsultaPagamentoErro(msg, etapa, passos, classificarErro(e, { conteudoInesperado }));
  } finally {
    await browser?.close().catch(() => {});
  }
}

/** Preenche o form (Processo DEPRE), resolve o captcha atual e confere no PRÓPRIO CLIENTE se o
 * palpite está certo ANTES de clicar em "Pesquisar". Retorna `false` sem submeter quando já dá
 * pra saber que está errado — o chamador pede uma imagem nova e tenta de novo, bem mais barato
 * (~1s) do que descobrir pela navegação (até 25s).
 *
 * FOR-237 (confirmado ao vivo em 2026-11-30, só leitura, autorizado): o `onblur` do campo do
 * captcha roda SÓ JavaScript no navegador —
 * `gx.getObj('', false).getUserControl('CAPTCHA1Container').CaptchaValidation(hash)` —, sem
 * nenhuma ida ao servidor (0 chamadas de rede capturadas num teste ao vivo), e grava o resultado
 * (0/1) no PRÓPRIO objeto de controle do GeneXus (`.ValidationResult`) — não no campo `GXState`
 * do formulário, que fica parado (hipótese antiga, testada e descartada: até um palpite
 * confirmado certo por fora não mudava o `GXState`). Ler esse sinal é exatamente o que o
 * navegador usa pra decidir se mostra "Nova Imagem" pra um humano — não é bypass, porque o
 * palpite testado é o que o OCR tentou ler de verdade, nunca forjado.
 *
 * Se não der pra ler esse sinal (ex.: o TJSP mudar a página e o controle sumir/mudar de nome),
 * `lerValidacaoCaptchaNoCliente` devolve `null` e caímos pro comportamento antigo — submete e
 * descobre pela navegação — em vez de travar.
 */
async function tentarBusca(
  page: Page,
  processoDepre: string,
): Promise<{ ok: boolean; sinalIlegivel: boolean }> {
  await page.locator('select[name="vOPCAOPESQUISA"], #vOPCAOPESQUISA').selectOption("01").catch(() => {});
  await page.locator('input[name="vPRP_PROCESSO"]').fill(processoDepre);

  const captchaImg = page.locator("#CAPTCHA1Container img");
  const imgSrc = await captchaImg.getAttribute("src");
  if (!imgSrc) throw new Error("imagem do captcha não encontrada");
  const imgUrl = new URL(imgSrc, page.url()).toString();
  const imgResponse = await page.request.get(imgUrl);
  const imgBuffer = await imgResponse.body();
  const guess = await solveCaptcha(imgBuffer);

  // Limpa o resultado da tentativa ANTERIOR antes de preencher o palpite novo — sem isso, se o
  // onblur de baixo demorar mais que a folga de 150ms, dá pra ler por engano um "1"/"0" que
  // sobrou de outra imagem (achado da revisão). Depois disso, `.ValidationResult` só existe se
  // já tiver sido escrito pro palpite ATUAL.
  await limparValidacaoCaptchaNoCliente(page);

  const cfield = page.locator('input[name="cfield"], #_cfield');
  await cfield.fill(guess);
  await cfield.blur();
  await page.waitForTimeout(150); // folga pro onblur (síncrono, sem rede) rodar

  const valido = await lerValidacaoCaptchaNoCliente(page);
  if (valido === false) return { ok: false, sinalIlegivel: false }; // já sabemos: nem clica

  await page.locator('input[name="BUTTON3"]').click();
  try {
    await page.waitForURL(RESULTADO_RE, { timeout: 25_000 });
    return { ok: true, sinalIlegivel: valido === null };
  } catch {
    await page.waitForLoadState("networkidle").catch(() => {});
    return { ok: RESULTADO_RE.test(page.url()), sinalIlegivel: valido === null };
  }
}

/** Lê, no cliente, se o palpite de captcha já preenchido está certo (ver `tentarBusca`). `null` =
 * não deu pra ler o sinal (ex.: página mudou) — trate como "não sei", não como "errado". */
// `gx` é um global injetado pelo próprio runtime GeneXus da página do TJSP — sem tipagem;
// `globalThis` (em vez de `window`) evita depender da lib "DOM" no tsconfig deste projeto.
// Repetido (sem compartilhar função) de propósito: cada `page.evaluate` roda isolado dentro do
// navegador — não dá pra chamar uma função do lado do Node de dentro dele.
type ControleCaptchaTjsp = { ValidationResult?: unknown };
type GeneXusGlobal = { gx?: { getObj: (a: string, b: boolean) => { getUserControl: (n: string) => ControleCaptchaTjsp } } };

async function lerValidacaoCaptchaNoCliente(page: Page): Promise<boolean | null> {
  return page.evaluate(() => {
    try {
      const g = globalThis as unknown as GeneXusGlobal;
      const v = g.gx?.getObj("", false)?.getUserControl("CAPTCHA1Container")?.ValidationResult;
      return typeof v === "number" ? v === 1 : null;
    } catch {
      return null;
    }
  });
}

/** Zera o resultado da validação ANTERIOR (se houver) antes de preencher um palpite novo — evita
 * ler, por uma corrida (onblur mais lento que a folga de 150ms), o "0"/"1" de uma imagem anterior
 * como se fosse do palpite atual (achado da revisão). */
async function limparValidacaoCaptchaNoCliente(page: Page): Promise<void> {
  await page.evaluate(() => {
    try {
      const g = globalThis as unknown as GeneXusGlobal;
      const ctrl = g.gx?.getObj("", false)?.getUserControl("CAPTCHA1Container");
      if (ctrl) delete ctrl.ValidationResult;
    } catch {
      // melhor esforço — se não der, o pior caso é cair no fallback (sinalIlegivel)
    }
  });
}

/** Lê o resultado da página (FOR-171): classifica o HTML (grade / TXTNENHUM server-side / rodapé)
 * e confirma com a visibilidade COMPUTADA da mensagem `#TXTNENHUM` no navegador. Se os dois sinais
 * divergirem, o resultado é `falha` (nunca marcamos "consultado" na dúvida).
 *
 * Nota: a mensagem "Não foram encontrados Processos…" fica SEMPRE no HTML (oculta por CSS quando há
 * resultado) — só a visibilidade (não a presença) é sinal. Validado no portal real em 25/09/2026. */
async function lerResultado(page: Page) {
  const cls = classificarHtml(await page.content(), page.url());
  if (cls.resultado === "nao_consta") {
    const visivel = await page.locator("#TXTNENHUM").first().isVisible().catch(() => false);
    if (!visivel) {
      return { ...cls, resultado: "falha" as const, motivo: "sinais divergentes: HTML indica não consta, mas #TXTNENHUM não está visível no navegador" };
    }
  }
  return cls;
}

/** Clica no ícone "Selecionar" da 1ª linha — o GeneXus abre uma aba nova (via
 * `RCOOpenWindowRender.js` + `window.open`) que o Chromium trata como **download** (não
 * navegação normal): a aba não expõe uma URL utilizável (`page.url()` fica preso em `":"`)
 * e o corpo da resposta via CDP não é lido de forma confiável quando é tratado como
 * download ("No resource with given identifier found"). A forma correta é usar a própria
 * API de download do Playwright (`page.on("download")` + `download.path()`), com o
 * contexto criado com `acceptDownloads: true`. */
async function abrirRelatorioEExtrairPagamentos(context: BrowserContext, page: Page): Promise<Pagamento[]> {
  const icone = page.locator('input[type="image"][name^="vSELECIONAR_"]').first();
  // FOR-171: com linha na grade o ícone "Selecionar" TEM que existir e o PDF tem que baixar —
  // se não, é falha (não marcar "consultado" com 0 pagamentos na dúvida).
  if ((await icone.count()) === 0) throw new Error('ícone "Selecionar" da grade não encontrado');

  const downloadPromise = page.waitForEvent("download", { timeout: 20_000 }).catch(() => null);
  const novaPaginaPromise = context.waitForEvent("page", { timeout: 20_000 }).catch(() => null);

  await icone.click({ timeout: 10_000 });
  const download = await downloadPromise;

  const novaPagina = await novaPaginaPromise;
  await novaPagina?.close().catch(() => {});

  if (!download) throw new Error("relatório de pagamentos (PDF) não foi baixado");
  const path = await download.path();
  if (!path) throw new Error("relatório de pagamentos (PDF) sem arquivo local");

  return parsePagamentosPdf(await pdfToText(path));
}

/** `pdftotext` (poppler) — mesma ferramenta já usada no pipeline DEPRE deste projeto
 * (bin/extract_depre.py) — extrai o texto do PDF do relatório (já salvo em disco pelo
 * Playwright via `download.path()`). */
async function pdfToText(pdfPath: string): Promise<string> {
  const { stdout } = await execFileAsync("pdftotext", ["-layout", pdfPath, "-"]);
  return stdout;
}

/** Extrai {data, valor, tipo} da seção "Pagamentos do Processo" do texto do PDF. */
function parsePagamentosPdf(texto: string): Pagamento[] {
  const pagamentos: Pagamento[] = [];
  const linhaRe = /(\d{2}\/\d{2}\/\d{4})\s+([\d.,]+)\s+(\S.*\S|\S)$/gm;
  let m: RegExpExecArray | null;
  while ((m = linhaRe.exec(texto))) {
    const [, dataBr, valorStr, tipo] = m;
    const [dd, mm, yyyy] = dataBr!.split("/");
    const valorCentavos = Math.round(parseFloat(valorStr!.replace(/\./g, "").replace(",", ".")) * 100);
    if (!Number.isFinite(valorCentavos)) continue;
    pagamentos.push({ data: `${yyyy}-${mm}-${dd}`, valorCentavos, tipo: tipo!.trim() || null });
  }
  return pagamentos;
}
