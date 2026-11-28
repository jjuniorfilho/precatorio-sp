// Acesso HTTP ao e-SAJ cpopg (deslogado). GET + retry/backoff/timeout.
// Padrão de sessão/CSRF espelha a edge function `search-by-document`.
import { request, Agent } from "undici";

// Despachante PRÓPRIO (undici do package.json, v6). Sem isso, `request` usa o despachante global, que no
// Node >= 24 é o undici v7 EMBUTIDO no Node, e ele rejeita `maxRedirections`
// ("InvalidArgumentError: maxRedirections is not supported, use the redirect interceptor"). Reproduzido
// em 28/11/2026 no servidor Windows (Node 24.15); VPS (Node 18) e Node 22 não sofriam disso.
const dispatcher = new Agent();
import { config, sleep } from "./config.js";

const UA =
  "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";

export interface Session {
  csrf: string | null;
  cookie: string;
  /** Persiste TODOS os Set-Cookie das respostas (inclui o cookie de afinidade do load balancer,
   * K-JSESSIONID-*). Só a sessão do requisitório liga isto: sem o cookie de afinidade o e-SAJ
   * manda a chamada AJAX das movimentações para outro nó do cluster e responde com erro. */
  mergeCookies?: boolean;
}

function baseHeaders(session?: Session, referer?: string | null, extra?: Record<string, string>): Record<string, string> {
  return {
    "User-Agent": UA,
    ...extra,
    "Accept-Language": "pt-BR,pt;q=0.9",
    ...(referer !== null ? { Referer: referer ?? `${config.esajBase}/open.do?servico=190101` } : {}),
    ...(session?.cookie ? { Cookie: session.cookie } : {}),
  };
}

/** GET com timeout + backoff (429/5xx/timeout). Retorna o HTML (texto). */
export async function fetchHtml(url: string, session?: Session, referer?: string, extraHeaders?: Record<string, string>): Promise<string> {
  let lastErr: unknown;
  for (let attempt = 0; attempt <= config.maxHttpRetry; attempt++) {
    try {
      const res = await request(url, {
        method: "GET",
        headers: baseHeaders(session, referer, extraHeaders),
        signal: AbortSignal.timeout(config.requestTimeoutMs),
        maxRedirections: 5,
        dispatcher,
      });
      if (res.statusCode === 429 || res.statusCode >= 500) {
        throw new Error(`HTTP ${res.statusCode}`);
      }
      if (session?.mergeCookies) session.cookie = mergeSetCookie(session.cookie, res.headers["set-cookie"]);
      return await res.body.text();
    } catch (err) {
      lastErr = err;
      if (attempt < config.maxHttpRetry) {
        await sleep(config.delayMs * Math.pow(2, attempt) + 250); // backoff exponencial
      }
    }
  }
  throw new Error(`fetchHtml falhou após retries: ${url} :: ${String(lastErr)}`);
}

/** Abre o formulário de consulta e captura _csrf + JSESSIONID. */
export async function getSession(): Promise<Session> {
  const res = await request(`${config.esajBase}/open.do?servico=190101`, {
    method: "GET",
    headers: baseHeaders(),
    signal: AbortSignal.timeout(config.requestTimeoutMs),
  });
  const html = await res.body.text();
  const csrf = html.match(/name="_csrf"[^>]+value="([^"]+)"/)?.[1] ?? null;
  const setCookie = ([] as string[]).concat(res.headers["set-cookie"] ?? []).join("; ");
  const jsession = setCookie.match(/JSESSIONID=([^;]+)/)?.[1];
  return { csrf, cookie: jsession ? `JSESSIONID=${jsession}` : "" };
}

/** CNJ "NNNNNNN-DD.AAAA.8.26.FFFF" → partes para o form de busca. */
export function parseCnj(cnj: string): { digitoAno: string; foro: string; full: string } | null {
  const m = cnj.match(/^(\d{7}-\d{2}\.\d{4})\.\d\.\d{2}\.(\d{4})$/);
  if (!m) return null;
  return { digitoAno: m[1]!, foro: m[2]!, full: cnj };
}

export const isCnj = (s: string) => /^\d{7}-\d{2}\.\d{4}\.\d\.\d{2}\.\d{4}$/.test(s);

/** DEPRE/requisitório (.0500): vive na Consulta de Requisitórios, não no cpopg comum. */
export const isDepre = (cnj: string): boolean => /\.8\.26\.0500$/.test(cnj);

/** Foro 0000: processo ainda sem distribuição/vara própria — nunca tem ficha no cpopg
 * (confirmado, não é suspeita). Nem e-SAJ nem eproc; não enfileira em lugar nenhum. */
export const naoDistribuido = (cnj: string): boolean => /\.8\.26\.0000$/.test(cnj);

const REQ_FORM = (base: string) => `${base}/abrirConsultaDeRequisitorios.do`;

/** Busca por número unificado (NUMPROC). Retorna o HTML da página de detalhe/lista. */
export async function searchByCnj(cnj: string, session: Session): Promise<string> {
  const p = parseCnj(cnj);
  if (!p) throw new Error(`CNJ inválido: ${cnj}`);
  const params = new URLSearchParams({
    cbPesquisa: "NUMPROC",
    numeroDigitoAnoUnificado: p.digitoAno,
    foroNumeroUnificado: p.foro,
    "dadosConsulta.valorConsultaNuUnificado": p.full,
    "dadosConsulta.tipoNuProcesso": "UNIFICADO",
    ...(session.csrf ? { _csrf: session.csrf } : {}),
  });
  return fetchHtml(`${config.esajBase}/search.do?${params}`, session);
}

/** Página de detalhe por código interno + foro. */
export async function showByCodigo(processoCodigo: string, foro: string, session: Session, referer?: string): Promise<string> {
  const params = new URLSearchParams({
    "processo.codigo": processoCodigo,
    "processo.foro": foro,
    "localPesquisa.cdLocal": foro,
  });
  return fetchHtml(`${config.esajBase}/show.do?${params}`, session, referer);
}

/** Movimentações do .0500 sob demanda (o HTML da ficha só traz o botão "Exibir movimentações").
 * Sem `cursor` → 1ª página (bloco completo); com `cursor` → próxima página (keyset, cursor opaco).
 * Espelha o `$.ajax` de show-26.1.0-10.js (GET `carregarMovimentacoesAjax.do`, XHR). */
export async function carregarMovimentacoesAjax(
  processoCodigo: string, session: Session, referer?: string, cursor?: string,
): Promise<string> {
  const params = new URLSearchParams({ "processo.codigo": processoCodigo });
  if (cursor) params.set("cursor", cursor);
  return fetchHtml(`${config.esajBase}/carregarMovimentacoesAjax.do?${params}`, session, referer, {
    "X-Requested-With": "XMLHttpRequest",
    Accept: "text/html, */*; q=0.01",
  });
}

// ---- Consulta de Requisitórios (.0500) --------------------------------------
// A ficha de um requisitório é a MESMA `show.do` de um processo normal (foro=0500),
// só que descoberta por um fluxo de busca próprio (consultaDeRequisitorios=true) e
// sem "Processo principal" (o .0500 já é a raiz). Espelha a edge `buscar-precatorio`.

/** Sessão da Consulta de Requisitórios: abre o form próprio e captura csrf+JSESSIONID. */
export async function getRequisitorioSession(): Promise<Session> {
  const res = await request(REQ_FORM(config.esajBase), {
    method: "GET",
    headers: baseHeaders(undefined, REQ_FORM(config.esajBase)),
    signal: AbortSignal.timeout(config.requestTimeoutMs),
  });
  const html = await res.body.text();
  const csrf = html.match(/name="_csrf"[^>]+value="([^"]+)"/)?.[1] ?? null;
  // A BUSCA segue como antes (só o JSESSIONID — mandar também o cookie de afinidade do form fez a
  // busca devolver o formulário de novo, de forma intermitente). O cookie de afinidade da FICHA
  // chega no Set-Cookie do search.do e é guardado por mergeCookies p/ a chamada AJAX seguinte.
  const jsession = ([] as string[]).concat(res.headers["set-cookie"] ?? []).join("; ").match(/JSESSIONID=([^;]+)/)?.[1];
  return { csrf, cookie: jsession ? `JSESSIONID=${jsession}` : "", mergeCookies: true };
}

/** Referer p/ as chamadas autenticadas na consulta de requisitórios. */
export const reqReferer = (): string => REQ_FORM(config.esajBase);

/** Busca um requisitório (.0500) por número unificado. Retorna HTML (ficha ou lista). */
export async function searchRequisitorioByCnj(cnj: string, session: Session): Promise<string> {
  const p = parseCnj(cnj);
  if (!p) throw new Error(`CNJ inválido: ${cnj}`);
  const params = new URLSearchParams({
    conversationId: "",
    cbPesquisa: "NUMPROC",
    numeroDigitoAnoUnificado: p.digitoAno,
    foroNumeroUnificado: p.foro,
    "dadosConsulta.valorConsultaNuUnificado": p.full,
    "dadosConsulta.valorConsulta": "",
    "dadosConsulta.tipoNuProcesso": "UNIFICADO",
    consultaDeRequisitorios: "true",
    ...(session.csrf ? { _csrf: session.csrf } : {}),
  });
  return fetchHtml(`${config.esajBase}/search.do?${params}`, session, REQ_FORM(config.esajBase));
}

// ---- Busca por OAB (cpopg/search.do?cbPesquisa=NUMOAB) ------------------------
// Descobre TODOS os processos onde o advogado consta na capa (cadastro de partes do
// próprio TJSP) — ao contrário do ingest via Comunica/DJEN (ingest-oab.ts), não depende
// de ter havido publicação eletrônica citando o OAB, então é estritamente mais completo
// (confirmado: 268 processos via cpopg×OAB contra 230 "normais" via Comunica pro mesmo
// advogado). Sessão própria porque a paginação (trocarPagina.do) exige reenviar os
// cookies atualizados a cada página — em especial o cookie de afinidade do load balancer
// (K-JSESSIONID-*, além do JSESSIONID) — sem isso o e-SAJ roteia pra outro nó do cluster
// e a "página 2" simplesmente devolve a página 1 de novo (comportamento intermitente
// observado nos testes; resolvido persistindo+reenviando todos os Set-Cookie).
const PAGE_SIZE_OAB = 25;

function mergeSetCookie(prevCookie: string, setCookieHeader: string | string[] | undefined): string {
  const jar = new Map<string, string>();
  for (const part of prevCookie.split(";").map((s) => s.trim()).filter(Boolean)) {
    const eq = part.indexOf("=");
    if (eq > 0) jar.set(part.slice(0, eq), part.slice(eq + 1));
  }
  for (const raw of ([] as string[]).concat(setCookieHeader ?? [])) {
    const kv = raw.split(";")[0]?.trim() ?? "";
    const eq = kv.indexOf("=");
    if (eq > 0) jar.set(kv.slice(0, eq), kv.slice(eq + 1));
  }
  return [...jar.entries()].map(([k, v]) => `${k}=${v}`).join("; ");
}

export interface OabPage { html: string; totalProcessos: number; }

function parseTotalProcessos(html: string): number {
  return Number(html.match(/(\d+)\s*Processos?\s+encontrados?/i)?.[1] ?? "0");
}

/** Sessão p/ busca por OAB — igual getSession(), mas guarda todos os cookies (não só JSESSIONID). */
export async function getOabSession(): Promise<Session> {
  const res = await request(`${config.esajBase}/open.do?servico=190101`, {
    method: "GET",
    headers: baseHeaders(),
    signal: AbortSignal.timeout(config.requestTimeoutMs),
  });
  const html = await res.body.text();
  const csrf = html.match(/name="_csrf"[^>]+value="([^"]+)"/)?.[1] ?? null;
  const cookie = mergeSetCookie("", res.headers["set-cookie"] as string[] | undefined);
  return { csrf, cookie };
}

/** true se a página é o portal/gateway genérico do e-SAJ em vez da lista de resultados —
 * comportamento intermitente confirmado (afinidade de sessão imperfeita no cluster/LB deles:
 * a mesma URL+cookies às vezes cai num nó de backend sem o estado da busca em memória).
 * Acontece tanto via curl quanto via undici, com delay ou sem — não é algo pra evitar
 * mandando os headers "certos", é pra detectar e re-tentar. */
const isPortalGenerico = (html: string): boolean => !/Processos?\s+encontrados?/i.test(html);

async function requestOabPage(url: string, session: Session): Promise<OabPage> {
  let lastErr: unknown;
  for (let attempt = 0; attempt <= config.maxHttpRetry; attempt++) {
    try {
      const res = await request(url, {
        method: "GET",
        headers: { ...baseHeaders(session, null), Accept: "*/*" },
        signal: AbortSignal.timeout(config.requestTimeoutMs),
        maxRedirections: 0,
        dispatcher,
      });
      if (res.statusCode === 429 || res.statusCode >= 500) throw new Error(`HTTP ${res.statusCode}`);
      const html = await res.body.text();
      session.cookie = mergeSetCookie(session.cookie, res.headers["set-cookie"] as string[] | undefined);
      if (isPortalGenerico(html)) throw new Error("e-SAJ devolveu o portal genérico em vez dos resultados (afinidade de sessão) — retry");
      return { html, totalProcessos: parseTotalProcessos(html) };
    } catch (err) {
      lastErr = err;
      if (attempt < config.maxHttpRetry) await sleep(config.delayMs * Math.pow(2, attempt) + 250);
    }
  }
  throw new Error(`requestOabPage falhou após retries: ${url} :: ${String(lastErr)}`);
}

/** Página 1 da busca por OAB (todos os foros). oabNormalizada no formato "NUMEROSUF" (ex.: "185164SP"). */
export async function searchByOab(oabNormalizada: string, session: Session): Promise<OabPage> {
  const params = new URLSearchParams({
    conversationId: "",
    cbPesquisa: "NUMOAB",
    "dadosConsulta.valorConsulta": oabNormalizada,
    "dadosConsulta.tipoNuProcesso": "UNIFICADO",
    ...(session.csrf ? { _csrf: session.csrf } : {}),
  });
  return requestOabPage(`${config.esajBase}/search.do?${params}`, session);
}

/** Páginas seguintes da busca por OAB (pagina >= 2). */
export async function nextPageOab(oabNormalizada: string, pagina: number, session: Session): Promise<OabPage> {
  const params = new URLSearchParams({
    paginaConsulta: String(pagina),
    conversationId: "",
    cbPesquisa: "NUMOAB",
    "dadosConsulta.valorConsulta": oabNormalizada,
    "dadosConsulta.tipoNuProcesso": "UNIFICADO",
    ...(session.csrf ? { _csrf: session.csrf } : {}),
  });
  return requestOabPage(`${config.esajBase}/trocarPagina.do?${params}`, session);
}

export const totalPaginasOab = (totalProcessos: number): number => Math.ceil(totalProcessos / PAGE_SIZE_OAB);
