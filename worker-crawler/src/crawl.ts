// Orquestra a coleta de UM job: normaliza à raiz e monta a ProcessoTree.
// e-SAJ é GET sem captcha; #tabelaTodasMovimentacoes já vem no HTML.
import {
  getSession, searchByCnj, showByCodigo, isCnj, parseCnj, type Session,
  getRequisitorioSession, searchRequisitorioByCnj, reqReferer, carregarMovimentacoesAjax,
} from "./esaj.js";
import {
  load, extractCapa, extractPartes, extractAndamentos, extractPeticoesDiversas, extractMovimentacoesAjax,
  movimentacoesViaAjax, fichaSemConteudo, buscaRequisitorioUtil, extractDepre, extractDepreAndamentos, extractCnj,
  incidenteLinks, processoPrincLink, firstProcessoLink, tipoFromTexto, extractOrigemInfo,
  type OrigemInfo,
} from "./parse.js";
import { fetchAdvogadosByCnj, normNome } from "./comunica.js";
import { djenAdvogadosByCnj } from "./supabase.js";
import type { Andamento, CumprimentoData, IncidenteData, ProcessoPrincipalInfo, ProcessoTree } from "./types.js";
import { config, sleep } from "./config.js";

/** Andamentos de uma página do cpopg. Desde ~09/09/2026 o e-SAJ não traz mais a tabela de movimentações
 * no HTML da ficha do processo comum: só o botão "Exibir movimentações" e o conteúdo sai de
 * `carregarMovimentacoesAjax.do` (mesmo layout que o .0500 já tinha). Lia-se só o inline → 0 andamentos
 * e o job voltava "ok" vazio (sem datas de ofício, sem fase). Layout antigo (tabela inline) segue
 * funcionando. Falha do AJAX propaga: o job vai p/ retry em vez de gravar lista vazia como completa. */
async function andamentosDaPagina($: ReturnType<typeof load>, codigo: string, sess: Session): Promise<Andamento[]> {
  return coletarMovimentacoes($, codigo, sess, `${config.esajBase}/show.do`);
}

const isCumprimento = (texto: string) => /cumprimento|execu[çc][ãa]o de senten/i.test(texto);

/** lê o código interno da própria página. O e-SAJ atual não traz hidden inputs;
 * o código/foro internos vêm em `saj.env.queryString` (validado em HTML real). */
function selfCodigo($: ReturnType<typeof load>): { codigo: string; foro: string } | null {
  const qs = $.html().match(/saj\.env\.queryString\s*=\s*'([^']+)'/)?.[1] ?? "";
  const codigo = (qs.match(/processo\.codigo=([^&]+)/)?.[1]
    || $("#processoSelecionado").attr("value") || $("input[name='processo.codigo']").attr("value") || "").trim();
  const foro = (qs.match(/processo\.foro=([^&]+)/)?.[1]
    || $("input[name='processo.foro']").attr("value") || "").trim();
  return codigo ? { codigo, foro } : null;
}

/** Sobe via a.processoPrinc até a raiz; retorna {html,$,codigo,foro} da raiz. */
async function normalizeToRoot(seed: string, session: Session) {
  let html: string;
  let foroHint = isCnj(seed) ? parseCnj(seed)?.foro ?? "" : "";
  html = isCnj(seed) ? await searchByCnj(seed, session) : await showByCodigo(seed, foroHint, session);

  let $ = load(html);
  // Blindagem: se a busca não redirecionou ao detalhe (sem queryString → não é
  // ficha; pode ser lista de resultados/erro), segue o 1º link de processo.
  if (!selfCodigo($)) {
    const lst = firstProcessoLink($);
    if (lst) {
      await sleep(config.delayMs);
      html = await showByCodigo(lst.codigo, lst.foro || foroHint, session);
      $ = load(html);
    }
  }
  let current = selfCodigo($) ?? { codigo: seed, foro: foroHint };

  // climb
  for (let i = 0; i < 20; i++) {
    const link = processoPrincLink($);
    if (!link) break;
    await sleep(config.delayMs);
    html = await showByCodigo(link.codigo, link.foro || foroHint, session);
    $ = load(html);
    current = { codigo: link.codigo, foro: link.foro || foroHint };
  }
  return { html, $, codigo: current.codigo, foro: current.foro || foroHint };
}

async function buildIncidente(
  codigo: string, foro: string, texto: string, session: Session,
): Promise<IncidenteData> {
  await sleep(config.delayMs);
  const $ = load(await showByCodigo(codigo, foro, session));
  const capa = extractCapa($);
  const { ativas, passiva } = extractPartes($);
  const andamentos = await andamentosDaPagina($, codigo, session);
  return {
    processo_codigo: codigo,
    numero_incidente: texto.match(/(\d{5})/)?.[1] ?? null,
    tipo_previsto: tipoFromTexto(texto),
    numero_depre: extractDepre($("body").text()) ?? extractDepreAndamentos(andamentos),
    cnj: capa.cnj,
    status: capa.status,
    tramitacao_prioritaria: capa.tramitacao_prioritaria,
    valor_acao: capa.valor_acao,
    data_base: capa.data_base,
    partes_ativas: ativas,
    parte_passiva: passiva,
    andamentos,
  };
}

/** Coleta a árvore inteira a partir de um seed (CNJ recomendado). */
export async function crawlSeed(seed: string, session?: Session): Promise<ProcessoTree> {
  // Cookie de afinidade do load balancer (K-JSESSIONID-*): sem ele o AJAX das movimentações cai noutro nó e é
  // recusado. Vale SÓ dentro deste job: a sessão da raia é compartilhada entre jobs (index.ts), e ligar
  // mergeCookies nela acumula o cookie de afinidade e gruda as BUSCAS seguintes num nó ruim (medido na VPS em
  // 13/11: erro de busca foi de ~20% para 92% por lote; ver buscarFichaRequisitorio). Daí a cópia por job.
  const sess: Session = { ...(session ?? (await getSession())), mergeCookies: true };
  const root = await normalizeToRoot(seed, sess);
  const capa = extractCapa(root.$);

  // Blindagem: a busca não resolveu uma ficha real (não saiu do seed e sem
  // capa/incidentes) → falha o job p/ re-tentar via fila, em vez de gravar lixo.
  // Anexa um trecho do corpo recebido: sem isso, "não retornou página de detalhe" fica
  // indistinguível entre página de manutenção do TJSP, bloqueio, e CNJ que nunca foi e-SAJ.
  if (root.codigo === seed && !capa.cnj && !capa.classe && incidenteLinks(root.$).length === 0) {
    const corpo = root.$("body").text().replace(/\s+/g, " ").trim().slice(0, 200);
    throw new Error(`busca não retornou página de detalhe para seed=${seed} :: corpo="${corpo}"`);
  }

  const andamentosRaiz = await andamentosDaPagina(root.$, root.codigo, sess);

  // No nível raiz, os a.incidente costumam ser os Cumprimentos de Sentença.
  const rootLinks = incidenteLinks(root.$);
  const cumprimentos: CumprimentoData[] = [];

  const cumpLinks = rootLinks.filter((l) => isCumprimento(l.texto));
  const directIncidentLinks = rootLinks.filter((l) => !isCumprimento(l.texto));

  // cumprimentos "de verdade"
  for (const c of cumpLinks) {
    await sleep(config.delayMs);
    const $c = load(await showByCodigo(c.codigo, c.foro || root.foro, sess));
    // FOR-201: extrai SEMPRE os andamentos da própria página do cumprimento — $c já é
    // buscada de qualquer forma (zero custo de rede extra), só não era parseada pra
    // andamentos quando existia incidente-filho real. Sem isso, as movimentações do
    // cumprimento (ex. cessão de crédito que só aparece aqui, não no incidente-filho)
    // eram descartadas em memória, nunca persistidas em lugar nenhum.
    const andamentosCumprimento = await andamentosDaPagina($c, c.codigo, sess);
    const leafLinks = incidenteLinks($c).filter((l) => !isCumprimento(l.texto));
    const incidentes: IncidenteData[] = [];
    for (const l of leafLinks) incidentes.push(await buildIncidente(l.codigo, l.foro || root.foro, l.texto, sess));
    // Opção A: cumprimento sem incidente → placeholder Indefinido com os andamentos do cumprimento
    if (incidentes.length === 0) {
      const capaC = extractCapa($c);
      const partesC = extractPartes($c);
      incidentes.push({
        processo_codigo: `${c.codigo}#placeholder`,
        numero_incidente: null,
        tipo_previsto: "Indefinido",
        numero_depre: extractDepre($c("body").text()) ?? extractDepreAndamentos(andamentosCumprimento),
        cnj: capaC.cnj,
        status: capaC.status,
        tramitacao_prioritaria: capaC.tramitacao_prioritaria,
        valor_acao: capaC.valor_acao,
        data_base: capaC.data_base,
        partes_ativas: partesC.ativas,
        parte_passiva: partesC.passiva,
        andamentos: andamentosCumprimento,
      });
    }
    // CNJ do cumprimento vem no texto do link (a folha não traz #numeroProcesso).
    cumprimentos.push({
      processo_codigo: c.codigo, cnj: extractCnj(c.texto), incidentes,
      andamentos: andamentosCumprimento,
    });
  }

  // incidentes pendurados direto na raiz (sem cumprimento) → cumprimento sintético
  if (directIncidentLinks.length > 0) {
    const incidentes: IncidenteData[] = [];
    for (const l of directIncidentLinks) incidentes.push(await buildIncidente(l.codigo, l.foro || root.foro, l.texto, sess));
    // FOR-196: cumprimento sintético — a execução corre no próprio processo, sem CNJ
    // de cumprimento separado. Usa o CNJ da própria raiz (capa.cnj), não null — senão
    // "Cumprimento de Sentença" fica em branco (achado: 347.482 incidentes afetados).
    // FOR-201: sem andamentos próprios aqui (não é uma página distinta da raiz) — os
    // andamentos da raiz já são capturados 1x em tree.andamentos, no retorno abaixo.
    cumprimentos.push({ processo_codigo: `${root.codigo}#cumprimento`, cnj: capa.cnj, incidentes, andamentos: [] });
  }

  // raiz sem nada → placeholder no nível raiz (só cálculo homologado, p.ex.)
  if (cumprimentos.length === 0) {
    const partesRoot = extractPartes(root.$);
    cumprimentos.push({
      processo_codigo: `${root.codigo}#cumprimento`,
      // FOR-196: idem acima — herda o CNJ da raiz em vez de null.
      cnj: capa.cnj,
      // FOR-201: idem — sem página própria, os andamentos da raiz vão em tree.andamentos.
      andamentos: [],
      incidentes: [{
        processo_codigo: `${root.codigo}#placeholder`,
        numero_incidente: null, tipo_previsto: "Indefinido",
        numero_depre: extractDepre(root.$("body").text()) ?? extractDepreAndamentos(andamentosRaiz),
        cnj: capa.cnj, status: capa.status, tramitacao_prioritaria: capa.tramitacao_prioritaria,
        valor_acao: capa.valor_acao, data_base: capa.data_base,
        partes_ativas: partesRoot.ativas, parte_passiva: partesRoot.passiva,
        andamentos: andamentosRaiz,
      }],
    });
  }

  // Enriquecimento de OAB (e-SAJ não traz OAB; vem do DJEN). As publicações estão
  // sob o CNJ do seed (o número que o DJEN flagou) — que pode diferir do CNJ da raiz
  // quando há subida ao processo de conhecimento. Considera ambos. Casa por nome normalizado.
  // DJEN-first: lê os advogados já estruturados na ingestão; só vai à API ao vivo se o
  // banco não tiver nada (ex.: processo que não veio do DJEN). Best-effort.
  const cnjsParaOab = [...new Set([isCnj(seed) ? seed : null, capa.cnj].filter(Boolean) as string[])];
  const oabMap = await djenAdvogadosByCnj(cnjsParaOab.map((c) => c.replace(/\D/g, "")));
  if (oabMap.size === 0) {
    for (const c of cnjsParaOab) for (const [k, v] of await fetchAdvogadosByCnj(c)) if (!oabMap.has(k)) oabMap.set(k, v);
  }
  if (oabMap.size) {
    for (const c of cumprimentos) {
      for (const inc of c.incidentes) {
        for (const pa of inc.partes_ativas) {
          for (const adv of pa.advogados) {
            const hit = oabMap.get(normNome(adv.nome));
            if (hit) { adv.oab = hit.oab; adv.oab_normalizada = hit.oab_normalizada; adv.sem_oab = false; }
          }
        }
      }
    }
  }

  return {
    processo_codigo: root.codigo,
    cnj: capa.cnj,
    foro: capa.foro ?? root.foro,
    classe: capa.classe,
    assunto: capa.assunto,
    distribuicao: capa.distribuicao,
    valor_acao: capa.valor_acao,
    data_base: capa.data_base,
    status: capa.status,
    cumprimentos,
    // FOR-201: andamentos da própria página raiz — root.$ já está em memória
    // (normalizeToRoot), zero custo de rede extra pra capturar isso.
    andamentos: andamentosRaiz,
  };
}

// FOR-195 — busca só a página do processo indicado (sem subir a árvore, sem persistir) e
// extrai o link de volta pra ação principal (a.processoPrinc), se existir. Usado pelo backfill
// de legado (`backfill-legado-cumprimento-principal.ts`): os ~11.202 `processos` legado
// (`processo_codigo LIKE 'LEGADO-%'`) hoje representam, por engano, o CUMPRIMENTO como se fosse a
// raiz (promovido a "raiz" porque o seed que originou aquela reconciliação foi o próprio CNJ do
// cumprimento, não um código e-SAJ real). Esta função busca a página desse processo e segue
// `a.processoPrinc`, exatamente como `normalizeToRoot` faria — mas só 1 (ou 2, se achar)
// página(s), sem incidentes/cumprimentos/persistTree.
//
// null = a própria página já é raiz (sem `a.processoPrinc`) — regra espelhada na FOR-196: nada
// a fazer, o processo já está corretamente representado.
//
// `seed` aceita tanto um código e-SAJ interno quanto um CNJ (mesma distinção que
// `normalizeToRoot` faz via `isCnj`) — necessário porque ~98% da população real (candidatos cujo
// `processos.processo_codigo` ainda é `LEGADO-...`, nunca um código e-SAJ real) só tem o CNJ como
// ponto de entrada conhecido (achado do code-review FOR-195: a versão original só aceitava
// código e-SAJ, cobrindo só os ~200 casos já promovidos a código real por outro crawl anterior).
export async function fetchProcessoPrincipal(
  seed: string, foro: string, session: Session,
): Promise<ProcessoPrincipalInfo | null> {
  const foroHint = isCnj(seed) ? parseCnj(seed)?.foro ?? foro : foro;
  let $ = isCnj(seed) ? load(await searchByCnj(seed, session)) : load(await showByCodigo(seed, foroHint, session));

  // Blindagem só necessária no caminho por CNJ (`normalizeToRoot` tem a mesma): a busca por CNJ
  // pode cair numa lista de resultados em vez da ficha direta — segue o 1º link de processo nesse
  // caso. `showByCodigo` com um código e-SAJ exato nunca cai em lista, por isso o caminho por
  // código (seed não-CNJ) segue direto pra `processoPrincLink`, como antes.
  if (isCnj(seed) && !selfCodigo($)) {
    const lst = firstProcessoLink($);
    if (!lst) return null; // CNJ não encontrado no e-SAJ
    await sleep(config.delayMs);
    $ = load(await showByCodigo(lst.codigo, lst.foro || foroHint, session));
  }

  const link = processoPrincLink($);
  if (!link) return null;

  await sleep(config.delayMs);
  const $p = load(await showByCodigo(link.codigo, link.foro || foroHint, session));
  const capa = extractCapa($p);
  const { passiva } = extractPartes($p);

  return {
    processo_codigo: link.codigo,
    foro: capa.foro ?? link.foro ?? foroHint,
    cnj: capa.cnj,
    classe: capa.classe,
    assunto: capa.assunto,
    distribuicao: capa.distribuicao,
    valor_acao: capa.valor_acao,
    data_base: capa.data_base,
    status: capa.status,
    ente_nome: passiva?.nome ?? null,
    ente_esfera: passiva?.ente_esfera ?? null,
    flag_sp: !!passiva && passiva.ente_esfera !== "Outro",
  };
}

const MAX_TENTATIVAS_BUSCA = 6;

/** Fila de exclusão mútua das BUSCAS de requisitório. Medido na VPS (2026-10-27, worker parado, IP
 * em silêncio 10 min): o mesmo CNJ-controle devolve a ficha em 8/10 buscas SEQUENCIAIS, mas só 1/12
 * quando 6 buscas disparam juntas — o e-SAJ não aguenta buscas simultâneas do mesmo IP (as 6 lanes
 * do worker se atrapalhavam). Só a busca é serializada; ficha/AJAX das lanes seguem em paralelo. */
let filaBuscaRequisitorio: Promise<unknown> = Promise.resolve();
function emFilaDeBusca<T>(fn: () => Promise<T>): Promise<T> {
  const r = filaBuscaRequisitorio.then(fn, fn);
  filaBuscaRequisitorio = r.catch(() => {});
  return r;
}

/** Busca o .0500 na Consulta de Requisitórios. Medido na VPS (2026-10-26): a busca devolve uma
 * página-stub (só o aviso "digite a senha do processo", sem capa/partes) em ~50% das tentativas, de
 * forma ALEATÓRIA por busca (mesmo CNJ abre e falha; boas e "ruins" têm a mesma taxa) — o load balancer
 * do e-SAJ manda parte das buscas a um nó que não serve a ficha. Mandar o cookie de afinidade
 * (K-JSESSIONID-*) na BUSCA piora para 0% (trava no nó ruim), e reaproveitar a sessão entre buscas
 * também gruda a falha. Então: cada tentativa usa uma sessão NOVA (só JSESSIONID) e, vindo o stub,
 * tenta de novo (até MAX_TENTATIVAS_BUSCA; com 50% por tentativa, falhar todas ≈ 1,6%). O cookie de
 * afinidade só entra depois, na chamada AJAX das movimentações (Session.mergeCookies), com a ficha
 * já em mãos. `session` (smoke/testes), quando dada, vale só p/ a 1ª tentativa. */
async function buscarFichaRequisitorio(seed: string, session?: Session): Promise<{ html: string; sess: Session }> {
  let ultimo: { html: string; sess: Session } | null = null;
  for (let i = 0; i < MAX_TENTATIVAS_BUSCA; i++) {
    if (i > 0) await sleep(config.delayMs);
    const { html, sess } = await emFilaDeBusca(async () => {
      const sess = i === 0 && session ? session : await getRequisitorioSession();
      return { html: await searchRequisitorioByCnj(seed, sess), sess };
    });
    ultimo = { html, sess };
    if (buscaRequisitorioUtil(load(html))) return ultimo;
  }
  return ultimo!; // todas vieram stub: o guard de crawlRequisitorio lança com o corpo recebido
}

const MAX_PAGINAS_MOVIMENTACOES = 500; // trava de segurança contra cursor em loop

/** Todas as movimentações de uma ficha .0500. Layout antigo: já vêm no HTML. Layout atual: o HTML
 * traz só o botão "Exibir movimentações" (ou a 1ª página + cursor) e o resto sai de
 * `carregarMovimentacoesAjax.do` — pagina por cursor até acabar. Falha de rede propaga (o job vai p/
 * retry): gravar uma lista truncada como se fosse completa é exatamente o bug que isto corrige. */
async function coletarMovimentacoes(
  $: ReturnType<typeof load>, codigo: string, sess: Session, referer: string = reqReferer(),
): Promise<Andamento[]> {
  const inline = extractAndamentos($);
  if (!movimentacoesViaAjax($)) return inline;

  const out: Andamento[] = [...inline];
  // Botão (nenhuma página inline) → começa pela 1ª página; senão continua do cursor inline.
  let cursor: string | null = $("#cursorMovimentacoesPaginado").attr("value")?.trim() || null;
  const comecaDoZero = inline.length === 0 && !cursor;
  const vistos = new Set<string>();
  for (let i = 0; i < MAX_PAGINAS_MOVIMENTACOES; i++) {
    if (!comecaDoZero && !cursor) break;
    if (i > 0 || comecaDoZero) await sleep(config.delayMs);
    const html = await carregarMovimentacoesAjax(codigo, sess, referer, i === 0 && comecaDoZero ? undefined : cursor ?? undefined);
    const pag = extractMovimentacoesAjax(html);
    out.push(...pag.andamentos);
    if (!pag.cursor || vistos.has(pag.cursor)) break;
    vistos.add(pag.cursor);
    cursor = pag.cursor;
  }
  return out;
}

/** A ficha do requisitório pede a senha do processo (ou certificado) — sem acesso público. */
export class SenhaProcessoError extends Error {
  constructor(seed: string) {
    super(`requisitório exige senha do processo seed=${seed}`);
    this.name = "SenhaProcessoError";
  }
}

export interface RequisitorioResult {
  tree: ProcessoTree;
  origem: string[]; // CNJs do(s) processo(s) de origem → enfileirar p/ o cpopg
  origemInfo: OrigemInfo[]; // idem, com o número do incidente de origem quando presente
  precatorio: { processo_depre: string; valor_acao: number | null; status: string | null; devedora: string | null };
}

/** Coleta UM requisitório (.0500) na Consulta de Requisitórios. A ficha é a mesma
 * `show.do` de um processo normal (foro=0500), mas SEM "Processo principal" (o .0500
 * já é a raiz). Reusa os parsers; monta uma árvore de 1 incidente (Precatorio) e
 * devolve os CNJs de origem + os campos do precatório p/ reuso em `precatorios`. */
export async function crawlRequisitorio(seed: string, session?: Session): Promise<RequisitorioResult> {
  const { html: html0, sess } = await buscarFichaRequisitorio(seed, session);
  let html = html0;
  let $ = load(html);
  // Sem ficha direta → segue o 1º link de resultado (lista da busca).
  let self = selfCodigo($);
  if (!self) {
    const lst = firstProcessoLink($);
    if (lst) {
      await sleep(config.delayMs);
      html = await showByCodigo(lst.codigo, lst.foro || "500", sess, reqReferer());
      $ = load(html);
      self = selfCodigo($);
    }
  }
  const codigo = self?.codigo ?? seed;
  const foro = self?.foro || "500";

  const capa = extractCapa($);
  // Blindagem: não resolveu ficha real → falha p/ re-tentar (não grava lixo).
  // (a) busca que nunca saiu do seed; (b) página sem conteúdo de ficha (aviso de senha/segredo de
  // justiça etc. — o código interno vem no JS mesmo assim). Mesmo prefixo de erro: já é classificado
  // como bloqueio_suspeito (index.ts) e NÃO persiste, preservando o que djen_depre já tem.
  if ((codigo === seed && !capa.cnj && !capa.classe && incidenteLinks($).length === 0) || fichaSemConteudo($)) {
    // Portal exigindo "Senha do processo" (res. 121 CNJ): não é falha nem bloqueio — o index.ts pula o job.
    if (/digite a senha do processo/i.test($("body").text())) throw new SenhaProcessoError(seed);
    const corpo = $("body").text().replace(/\s+/g, " ").trim().slice(0, 200);
    throw new Error(`requisitório não retornou página de detalhe para seed=${seed} :: corpo="${corpo}"`);
  }

  const { ativas, passiva } = extractPartes($);
  // Movimentação completa (paginada via AJAX no layout atual) + "Petições diversas" (tabela
  // separada, ex.: "Comunicado de Acordo de Requisitório").
  const movimentacoes = await coletarMovimentacoes($, codigo, sess);
  const andamentos = [...movimentacoes, ...extractPeticoesDiversas($)];
  const cnj = capa.cnj ?? (isCnj(seed) ? seed : null);
  const origemInfo = extractOrigemInfo($);
  const origem = origemInfo.map((o) => o.cnj);

  // OAB (DJEN-first): publicações do .0500 estão sob o próprio número.
  if (ativas.some((pa) => pa.advogados.length)) {
    const oabMap = await djenAdvogadosByCnj([seed.replace(/\D/g, "")]);
    if (oabMap.size === 0) for (const [k, v] of await fetchAdvogadosByCnj(seed)) if (!oabMap.has(k)) oabMap.set(k, v);
    for (const pa of ativas) {
      for (const adv of pa.advogados) {
        const hit = oabMap.get(normNome(adv.nome));
        if (hit) { adv.oab = hit.oab; adv.oab_normalizada = hit.oab_normalizada; adv.sem_oab = false; }
      }
    }
  }

  const incidente: IncidenteData = {
    processo_codigo: codigo,
    numero_incidente: null,
    tipo_previsto: "Precatorio",
    numero_depre: cnj ?? seed,
    cnj,
    status: capa.status,
    tramitacao_prioritaria: capa.tramitacao_prioritaria,
    valor_acao: capa.valor_acao,
    data_base: capa.data_base,
    partes_ativas: ativas,
    parte_passiva: passiva,
    andamentos,
    // Toda ficha .0500 tem movimentação; zero linhas = não leu (layout mudou/erro silencioso).
    leitura_completa: movimentacoes.length > 0,
  };
  const tree: ProcessoTree = {
    processo_codigo: codigo,
    cnj,
    foro,
    classe: capa.classe ?? "Precatório",
    assunto: capa.assunto,
    distribuicao: capa.distribuicao,
    valor_acao: capa.valor_acao,
    data_base: capa.data_base,
    status: capa.status,
    // FOR-201: persistRequisitorio não lê tree.andamentos nem o andamentos deste
    // cumprimento sintético — a ficha .0500 já grava os próprios em
    // djen_depre.andamentos separadamente (variável `andamentos` acima).
    cumprimentos: [{ processo_codigo: `${codigo}#requisitorio`, cnj: null, incidentes: [incidente], andamentos: [] }],
    andamentos: [],
  };
  return {
    tree,
    origem,
    origemInfo,
    precatorio: { processo_depre: cnj ?? seed, valor_acao: capa.valor_acao, status: capa.status, devedora: passiva?.nome ?? null },
  };
}
