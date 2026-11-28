// Quadro de status dos crawlers (só leitura). Chama a RPC public.crawler_status_quadro() com o login do crawler
// e imprime tabelas em Markdown. Uso (na VPS, onde está o .env):
//   cd /opt/precatorio-worker && node scripts/status-quadro.mjs [.env.comum]
// Requer sql/2026-11-28_crawler_status_quadro.sql aplicado.
import { createClient } from "@supabase/supabase-js";
import dotenv from "dotenv";
import WebSocket from "ws"; // Node 18 não tem WebSocket nativo (mesmo workaround do src/supabase.ts)
dotenv.config({ path: process.argv[2] ?? ".env.comum" });

const sb = createClient(process.env.SUPABASE_URL, process.env.SUPABASE_ANON_KEY, { auth: { persistSession: false }, realtime: { transport: WebSocket } });
const { error: eAuth } = await sb.auth.signInWithPassword({ email: process.env.ADMIN_EMAIL, password: process.env.ADMIN_PASSWORD });
if (eAuth) { console.error("login falhou:", eAuth.message); process.exit(1); }
const { data, error } = await sb.rpc("crawler_status_quadro");
if (error) { console.error("RPC crawler_status_quadro:", error.message, "\n(aplicar sql/2026-11-28_crawler_status_quadro.sql?)"); process.exit(2); }

const n = (x) => Number(x ?? 0).toLocaleString("pt-BR");
const fmtH = (h) => h < 1 ? `${Math.round(h * 60)} min` : h < 48 ? `${h.toFixed(1)} h` : `${(h / 24).toFixed(1)} dias`;
const ago = (iso) => { if (!iso) return "—"; const m = (Date.now() - new Date(iso).getTime()) / 60000; return m < 90 ? `há ${Math.round(m)} min` : `há ${(m / 60).toFixed(1)} h`; };

// quem atende cada fila (mapa fixo; ajustar se a topologia mudar)
const ATENDE = {
  depre: "vps-a-depre + mac-depre",
  comum_prioritaria: "vps-a-comum + vps-b-comum + mac-local",
  comum_refresh: "vps-a-comum + vps-b-comum + mac-local",
  comum_backfill: "win-backfill-01 (+ comuns quando ociosos)",
};

console.log(`## Status dos crawlers — ${new Date(data.gerado_em).toISOString().replace("T", " ").slice(0, 16)} UTC\n`);

console.log("### Por fila (saldo e expectativa de conclusão)\n");
console.log("| Fila | Atendida por | Processado 24h | Média/h (24h) | Ritmo atual (3h/h) | Entrada/h | Pendente | Em proc. | Conclusão |");
console.log("|---|---|---:|---:|---:|---:|---:|---:|---|");
let totPend = 0, tot24 = 0;
for (const f of data.filas) {
  const media = f.total_24h / 24, ritmo = f.total_3h / 3, entrada = f.entrada_24h / 24;
  const usa = ritmo > 0 ? ritmo : media;
  const liquido = usa - entrada;
  totPend += Number(f.pendentes); tot24 += Number(f.total_24h);
  let eta;
  if (Number(f.pendentes) === 0) eta = "fila zerada";
  else if (usa <= 0) eta = "parada";
  else if (liquido <= 0) eta = "**não zera** (entrada ≥ ritmo)";
  else eta = `~${fmtH(f.pendentes / liquido)}`;
  console.log(`| ${f.fila} | ${ATENDE[f.fila] ?? "—"} | ${n(f.total_24h)} | ${n(Math.round(media))} | ${n(Math.round(ritmo))} | ${n(Math.round(entrada))} | ${n(f.pendentes)} | ${n(f.processando)} | ${eta} |`);
}
console.log(`| **Total** | | **${n(tot24)}** | **${n(Math.round(tot24 / 24))}** | | | **${n(totPend)}** | | |`);

console.log("\n### Por worker (24h)\n");
console.log("| Worker | ok | erro | senha | Total 24h | Média/h | Ritmo 3h/h | % falha | Em proc. | Último job |");
console.log("|---|---:|---:|---:|---:|---:|---:|---:|---:|---|");
for (const w of data.workers) {
  const falha = w.total_24h ? (100 * w.erro_24h / w.total_24h).toFixed(1) + "%" : "—";
  console.log(`| ${w.claimed_by} | ${n(w.ok_24h)} | ${n(w.erro_24h)} | ${n(w.segredo_24h)} | ${n(w.total_24h)} | ${n(Math.round(w.total_24h / 24))} | ${n(Math.round(w.total_3h / 3))} | ${falha} | ${n(w.processando)} | ${ago(w.ultimo_job)} |`);
}
console.log("\n_Média/h = total 24h ÷ 24 (subestima workers que subiram há pouco). Ritmo 3h = total 3h ÷ 3: mistura workers que pararam ou subiram há menos de 3 h, então a ETA só é confiável com a topologia estável por 3 h. ETA = pendente ÷ (ritmo atual − entrada/h)._");
