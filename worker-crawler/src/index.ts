// FOR-71 — Worker crawler e-SAJ. Loop: claim → crawl → persist → classify → complete/fail.
import { config, assertConfig, sleep } from "./config.js";
import { getSession, getRequisitorioSession, isDepre, type Session } from "./esaj.js";
import { crawlSeed, crawlRequisitorio, SenhaProcessoError } from "./crawl.js";
import { supabase, ensureAuth, claimJobs, completeJob, skipJobSegredoJustica, failJob, classifyProcesso, persistTree, persistRequisitorio, enqueueJob, resetOrfaosCrawlerQueue, parkAsEproc, vincularNumeroDepreReverso } from "./supabase.js";
import { startHttpServer } from "./http-server.js";
import { motivoReciclar } from "./reciclar.js";
import { formatarLogJob, formatarLogLote } from "./joblog.js";
import { classificarErro } from "./erro-categoria.js";
import type { QueueJob } from "./types.js";

async function rotinaHabilitada(): Promise<boolean> {
  const { data } = await supabase.from("coleta_config").select("enabled").eq("rotina", "crawler_esaj").maybeSingle();
  return data ? (data as { enabled: boolean }).enabled : true; // default ligado
}

const ORFAO_LIMITE_MIN = 60; // 1h — nenhum job legítimo fica "processando" tanto tempo

/** Self-heal: jobs travados em "processando" nunca são reclamados de novo por
 * claim_crawler_jobs (que só pega "pendente") — acontece quando o worker morre no meio de
 * um lote (ex.: pm2 max-memory-restart). Reseta pra "pendente" na subida. Via RPC (não
 * UPDATE direto): RLS bloqueia escrita em crawler_queue quando o worker roda sem
 * service_role (anon key + login admin) — confirmado em produção (ver commit). */
async function selfHealOrfaos(): Promise<number> {
  try {
    const n = await resetOrfaosCrawlerQueue(ORFAO_LIMITE_MIN);
    if (n > 0) console.log(`[self-heal] ${n} job(s) "processando" órfão(s) resetado(s) pra "pendente"`);
    return n;
  } catch (err) {
    console.error("[self-heal] erro ao resetar órfãos:", err);
    return 0;
  }
}

/** FOR-108: registra cada subida do processo em coleta_runs — dá histórico de restart
 * visível no admin (hoje só dava pra ver via `pm2 describe` na VPS). */
async function logStartup(orfaosResetados: number): Promise<void> {
  await supabase.from("coleta_runs").insert({
    rotina: "worker_startup", status: "sucesso",
    started_at: new Date().toISOString(), finished_at: new Date().toISOString(),
    itens_ok: 0, itens_erro: 0, duracao_ms: 0,
    detalhe: { orfaos_resetados: orfaosResetados },
  }).then(() => {}, () => {});
}

/** FOR-116 — teto de tempo geral por job (não confundir com o timeout por requisição
 * HTTP individual em esaj.ts). Não cancela o trabalho em andamento de verdade (o
 * fetch/DB call "perdedor" continua rodando em segundo plano até resolver sozinho) —
 * mas libera a vaga do pool pra seguir pro próximo job, que é o que evita um
 * mega-processo travar o lote inteiro. */
class JobTimeoutError extends Error {}

function withJobTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new JobTimeoutError(`job excedeu o teto de ${ms}ms`)), ms);
    promise.then(
      (v) => { clearTimeout(timer); resolve(v); },
      (e) => { clearTimeout(timer); reject(e); },
    );
  });
}

/** Executa fn sobre items com no máximo `limit` em paralelo. Cada worker recebe um índice de
 * "raia" (lane) 0..limit-1 estável — usado pra dar a cada raia sua própria sessão e-SAJ, em
 * vez de compartilhar uma sessão entre requisições concorrentes (ver sessionPool abaixo). */
async function runPool<T>(items: T[], limit: number, fn: (item: T, lane: number) => Promise<void>): Promise<void> {
  let i = 0;
  const workers = Array.from({ length: Math.min(limit, items.length) }, async (_unused, lane) => {
    while (i < items.length) {
      const idx = i++;
      await fn(items[idx]!, lane);
    }
  });
  await Promise.all(workers);
}

// FOR-143/coleta — pool de sessões por raia (ver sql/2026-09-03_djen_link_diag.sql pro
// contexto da investigação de erro do TJSP). Duas mudanças em relação ao antes:
// 1) cada raia concorrente (config.concurrency) tem sua PRÓPRIA sessão (JSESSIONID) — antes,
//    as N raias do lote compartilhavam uma única sessão, ou seja, N conexões simultâneas
//    batendo no e-SAJ com o mesmo cookie ao mesmo tempo. Nenhum navegador real faz isso; é
//    um padrão que pode acionar detecção de abuso do TJSP.
// 2) a sessão de cada raia persiste ENTRE lotes (não só dentro de um `processBatch`) — antes,
//    toda vez que um lote era claimado, pedia-se uma sessão nova incondicionalmente. Com fila
//    cheia (backfill) isso cria uma sessão nova a cada ~1min, 24/7, sem parar — outro padrão
//    atípico de tráfego humano. Agora a sessão só é renovada quando expira por idade
//    (SESSION_MAX_AGE_MS, teto preventivo — não sabemos o timeout real do JSESSIONID do
//    TJSP) ou quando um HTTP 429/5xx explícito sugere que ela parou de funcionar.
const SESSION_MAX_AGE_MS = 15 * 60_000; // 15min — preventivo, TJSP não documenta o timeout real
interface LaneSessions { esaj: Session | null; esajAt: number; req: Session | null; reqAt: number; }
const lanes: LaneSessions[] = Array.from({ length: config.concurrency }, () => ({ esaj: null, esajAt: 0, req: null, reqAt: 0 }));

async function laneEsajSession(lane: number): Promise<Session> {
  const st = lanes[lane]!;
  if (!st.esaj || Date.now() - st.esajAt > SESSION_MAX_AGE_MS) {
    st.esaj = await getSession();
    st.esajAt = Date.now();
  }
  return st.esaj;
}
/** HTTP 429/5xx explícito (ver esaj.ts fetchHtml) é o único sinal confiável de "sessão morta"
 * que temos hoje — "não retornou página de detalhe" fica de fora de propósito: pode ser rota
 * errada (ver djen_link_diag), não necessariamente sessão inválida, então invalidar nesse
 * caso só geraria mais churn de sessão sem necessidade. */
const pareceSessaoMorta = (err: unknown) => /HTTP (429|5\d\d)/.test(String(err));

// fail_crawler_job (RPC, FOR-73) dá 3 tentativas antes de desistir em definitivo — espelhado
// aqui só pra saber, no worker, quando um job está na última chance.
const MAX_TENTATIVAS_FILA = 3;
/** Só a blindagem de crawlSeed (busca nunca saiu do seed — ver crawl.ts) conta como sinal de
 * "provavelmente eproc". A de crawlRequisitorio ("requisitório não retornou...") fica de fora
 * de propósito: .0500 é outro sistema (Consulta de Requisitórios), não faz sentido parcar em
 * eproc_pendentes. */
const buscaNuncaSaiuDoSeed = (err: unknown) => /^Error: busca não retornou página de detalhe para seed=/.test(String(err));
/** Espelha buscaNuncaSaiuDoSeed, só que pro erro equivalente de crawlRequisitorio (crawl.ts) —
 * usado só pra classificar (FOR-198); requisitórios nunca entram no parkAsEproc abaixo
 * (isDepre fica de fora de propósito, igual já era). */
const requisitorioNaoRetornouDetalhe = (err: unknown) => /^Error: requisitório não retornou página de detalhe para seed=/.test(String(err));

// Tempos (joblog.ts): fim do último job por raia e do último lote, para medir o intervalo entre execuções.
const fimPorRaia = new Map<number, number>();
let fimLoteAnterior: number | undefined;
const LOG_JOBS = (process.env.LOG_JOBS ?? "true") !== "false";

async function processBatch(jobs: QueueJob[]): Promise<{ ok: number; erro: number }> {
  let ok = 0, erro = 0;

  await runPool(jobs, config.concurrency, async (job, lane) => {
    const inicioMs = Date.now();
    const registrarTempo = (status: "ok" | "fail" | "skip") => {
      const fimMs = Date.now();
      if (LOG_JOBS) console.log(formatarLogJob({ lane: lane + 1, seed: job.processo_codigo, status, inicioMs, fimMs, fimAnteriorMs: fimPorRaia.get(lane) }));
      fimPorRaia.set(lane, fimMs);
    };
    try {
      let puladoPorSenha = false;
      await withJobTimeout((async () => {
        if (isDepre(job.processo_codigo)) {
          // Requisitório (.0500): ficha na Consulta de Requisitórios. NUNCA vira processo
          // principal — persiste na tabela DEPRE (djen_depre) com ficha + andamentos, e
          // enfileira a(s) ORIGEM(ns). O vínculo com o principal acontece depois: quando
          // a origem é crawleada, um dos seus incidentes referencia este .0500 (numero_depre).
          let req: Awaited<ReturnType<typeof crawlRequisitorio>>;
          try {
            req = await crawlRequisitorio(job.processo_codigo); // sessão própria por tentativa (ver buscarFichaRequisitorio)
          } catch (e) {
            // Portal pede a senha do processo: pula o job (não grava nada, não gasta tentativa).
            if (!(e instanceof SenhaProcessoError)) throw e;
            puladoPorSenha = true;
            return;
          }
          const { origem, origemInfo, tree } = req;
          await persistRequisitorio(tree, origemInfo);
          // origem do requisitório → cpopg. p_origem deve respeitar crawler_queue_origem_check
          // (valores aceitos: manual/refresh/backfill/caderno_dje). Usa "manual" como a edge.
          for (const cnj of origem) await enqueueJob(cnj, "manual");
        } else {
          const tree = await crawlSeed(job.processo_codigo, await laneEsajSession(lane));
          if (tree.cnj && isDepre(tree.cnj)) {
            // O seed não era .0500, mas o "climb" por link de Processo Principal (dentro de
            // crawlSeed/normalizeToRoot) subiu até um requisitório .0500 — a checagem de
            // isDepre() lá em cima só olha o seed original, não a raiz resolvida. Sem essa
            // segunda checagem aqui, esse .0500 seria persistido como processo raiz via
            // persistTree, violando a regra do FOR-70 (nenhum .0500 é principal). Em vez
            // disso, reenfileira como requisitório de verdade — a próxima claim cai no ramo
            // isDepre() acima e persiste corretamente em djen_depre.
            await enqueueJob(tree.cnj, "manual");
          } else {
            const processoId = await persistTree(tree);
            await classifyProcesso(processoId);
            // FOR-156 — se esse CNJ foi descoberto como origem de algum .0500 com o
            // sufixo "/NNNN" já conhecido (djen_depre.origem_incidentes), vincula
            // numero_depre direto no incidente certo. No-op na maioria dos crawls
            // (só faz algo quando esse CNJ passou por essa origem específica).
            await vincularNumeroDepreReverso(job.processo_codigo, processoId);
          }
        }
      })(), config.jobTimeoutMs);
      if (puladoPorSenha) {
        await skipJobSegredoJustica(job.id, "portal exige senha do processo");
        console.log(`[skip] seed=${job.processo_codigo} exige senha do processo — segredo_justica`);
      } else {
        await completeJob(job.id, lane + 1); // FOR-200: raia 1-based só pra leitura humana no admin
      }
      registrarTempo(puladoPorSenha ? "skip" : "ok");
      ok++;
    } catch (err) {
      if (pareceSessaoMorta(err)) {
        if (isDepre(job.processo_codigo)) lanes[lane]!.req = null; else lanes[lane]!.esaj = null;
      }

      // FOR-198: classifica NA HORA do erro (decisão #1), com o mesmo contexto que já
      // existia pro diagnóstico abaixo — não duplica heurística nova. `semFichaNoESaj` é o
      // caso ambíguo documentado em crawl.ts (manutenção/bloqueio/CNJ-ausente indistinguíveis
      // numa tentativa isolada); `ultimaTentativa` é o único sinal extra que o pipeline já
      // tinha pra ir além de "incerto" — é a MESMA condição que já disparava parkAsEproc.
      const ultimaTentativa = job.tentativas + 1 >= MAX_TENTATIVAS_FILA;
      const semFichaNoESaj = isDepre(job.processo_codigo) ? requisitorioNaoRetornouDetalhe(err) : buscaNuncaSaiuDoSeed(err);
      const categoria = classificarErro(err, {
        conteudoInesperado: semFichaNoESaj,
        naoEncontrado: !isDepre(job.processo_codigo) && ultimaTentativa && semFichaNoESaj,
      });
      await failJob(job.id, String(err), categoria, lane + 1).catch(() => {}); // FOR-200: raia
      erro++;
      registrarTempo("fail");
      console.error(`[fail] job=${job.id} seed=${job.processo_codigo} categoria=${categoria}:`, err);

      // Diagnóstico 2026-09: última tentativa + busca nunca resolveu o seed → o e-SAJ
      // provavelmente nunca teve esse CNJ (bug de roteamento na ingestão, ver
      // sistemaFromLink em ingest-djen.ts). Reclassifica pra eproc_pendentes em vez de
      // deixar morto em "erro" — não gera mais retry pra algo que nunca vai resolver.
      if (!isDepre(job.processo_codigo) && ultimaTentativa && buscaNuncaSaiuDoSeed(err)) {
        await parkAsEproc(job.processo_codigo).catch(() => {});
        console.log(`[reclassify] seed=${job.processo_codigo} esgotou tentativas sem ficha no e-SAJ → eproc_pendentes`);
      }
    }
    await sleep(config.delayMs);
  });

  return { ok, erro };
}

// Circuit breaker: quando o TJSP fica fora do ar (retorna 200 com página de manutenção em
// vez de 429/5xx), fetchHtml não tem o que reter­tar — cada job falha em segundos e o
// worker reivindicaria o lote inteiro em ritmo altíssimo, queimando `tentativas` da fila e
// (suspeita, ver sessão FOR-107) estressando memória/conexões o bastante pra derrubar o
// processo. Detecta taxa de erro muito alta num lote e pausa em vez de continuar batendo.
const CIRCUITO_TAXA_ERRO = 0.8; // 80%+
const CIRCUITO_LOTE_MINIMO = 10; // não dispara em lotes pequenos (ruído estatístico)
const CIRCUITO_COOLDOWN_MS = 10 * 60 * 1000; // 10min

async function tick(): Promise<{ processed: number; circuitoAberto: boolean }> {
  if (!(await rotinaHabilitada())) {
    console.log("[paused] crawler_esaj desabilitado em coleta_config");
    return { processed: 0, circuitoAberto: false };
  }
  const jobs = await claimJobs(config.claimBatch, config.jobTipo, config.workerId);
  if (jobs.length === 0) return { processed: 0, circuitoAberto: false };

  const startedAt = new Date().toISOString();
  const { data: run } = await supabase
    .from("coleta_runs").insert({ rotina: "crawler_esaj", status: "running", started_at: startedAt })
    .select("id").single();

  const t0 = Date.now();
  const { ok, erro } = await processBatch(jobs);

  if (run) {
    await supabase.from("coleta_runs").update({
      status: erro === 0 ? "sucesso" : ok === 0 ? "erro" : "erro_parcial",
      finished_at: new Date().toISOString(),
      itens_ok: ok, itens_erro: erro, duracao_ms: Date.now() - t0,
    }).eq("id", (run as { id: string }).id);
  }
  const fimLote = Date.now();
  console.log(formatarLogLote({ claimed: jobs.length, ok, erro, inicioMs: t0, fimMs: fimLote, fimLoteAnteriorMs: fimLoteAnterior }));
  fimLoteAnterior = fimLote;

  const taxaErro = erro / jobs.length;
  const circuitoAberto = jobs.length >= CIRCUITO_LOTE_MINIMO && taxaErro >= CIRCUITO_TAXA_ERRO;
  if (circuitoAberto) {
    // FOR-108: log do disparo do circuit breaker em coleta_runs — antes só existia no
    // console/pm2 logs, sem histórico visível no admin.
    await supabase.from("coleta_runs").insert({
      rotina: "circuit_breaker", status: "erro_parcial",
      started_at: startedAt, finished_at: new Date().toISOString(),
      itens_ok: ok, itens_erro: erro, duracao_ms: Date.now() - t0,
      detalhe: { taxa_erro: Math.round(taxaErro * 1000) / 10, lote: jobs.length, cooldown_ms: CIRCUITO_COOLDOWN_MS },
    }).then(() => {}, () => {});
  }
  return { processed: jobs.length, circuitoAberto };
}

async function main(): Promise<void> {
  assertConfig();
  await ensureAuth();
  // Self-heal: reinícios (ex.: max-memory-restart do pm2) deixam runs "running"
  // órfãos. Na subida, fecha os pendentes do crawler como erro.
  await supabase.from("coleta_runs")
    .update({ status: "erro", finished_at: new Date().toISOString() })
    .eq("rotina", "crawler_esaj").eq("status", "running");
  const orfaosResetados = await selfHealOrfaos();
  await logStartup(orfaosResetados);
  console.log(`worker-crawler iniciando · batch=${config.claimBatch} conc=${config.concurrency} loop=${config.loopEnabled} tipo=${config.jobTipo ?? "todos"} worker=${config.workerId ?? "-"}`);

  // FOR-102: endpoint HTTP roda no mesmo processo, em paralelo ao loop de coleta —
  // não bloqueia nem é bloqueado por ele (event loop do Node cuida disso sozinho).
  startHttpServer();

  if (!config.loopEnabled) { await tick(); return; }

  // loop contínuo; quando a fila esvazia, dorme POLL_EMPTY_MS
  for (;;) {
    let processed = 0, circuitoAberto = false;
    try {
      ({ processed, circuitoAberto } = await tick());
    } catch (err) {
      console.error("[tick] erro:", err);
    }
    if (circuitoAberto) {
      console.log(`[circuit-breaker] taxa de erro >= ${CIRCUITO_TAXA_ERRO * 100}% — TJSP provavelmente fora do ar, pausando ${CIRCUITO_COOLDOWN_MS / 60000}min`);
      await sleep(CIRCUITO_COOLDOWN_MS);
    } else if (processed === 0) {
      await sleep(config.pollEmptyMs);
    }

    // Entre lotes (nada em "processando"): recicla o processo se passou do limite de memória/uptime.
    const motivo = motivoReciclar(
      { rssBytes: process.memoryUsage().rss, uptimeMs: process.uptime() * 1000 },
      { maxRssMb: config.maxRssMb, maxUptimeHours: config.maxUptimeHours },
    );
    if (motivo) {
      console.log(`[reciclar] ${motivo} — saindo para o supervisor subir um processo novo`);
      process.exit(0);
    }
  }
}

main().catch((err) => {
  console.error("fatal:", err);
  process.exit(1);
});
