// Supervisor mínimo: mantém o worker (index.js) de pé em qualquer SO, sem pm2.
//   node dist/supervisor.js          -> sobe o worker e o sobe de novo sempre que ele sair
// Saída 0 = reciclagem planejada (ver reciclar.ts): sobe de novo na hora.
// Saída != 0 = crash: espera com backoff (2s, 4s, ... até 60s) para não entrar em loop apertado.
// SIGINT/SIGTERM são repassados ao worker e o supervisor encerra junto (não sobe de novo).
// Iniciar junto com a máquina: ver infra/windows/instalar-tarefa.ps1 (Windows) ou `pm2 startup` (Linux).
import { spawn, type ChildProcess } from "node:child_process";
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join, extname } from "node:path";

const CRASH_RAPIDO_MS = 30_000;
const BACKOFF_MIN_MS = 2_000;
const BACKOFF_MAX_MS = 60_000;

/** Espera antes de subir o worker de novo. Puro, testável. */
export function proximaEspera(
  saida: { codigo: number | null; duracaoMs: number },
  backoffAtualMs: number,
): { esperaMs: number; proximoBackoffMs: number } {
  if (saida.codigo === 0) return { esperaMs: 0, proximoBackoffMs: BACKOFF_MIN_MS };
  if (saida.duracaoMs >= CRASH_RAPIDO_MS) return { esperaMs: BACKOFF_MIN_MS, proximoBackoffMs: BACKOFF_MIN_MS };
  const esperaMs = Math.min(Math.max(backoffAtualMs, BACKOFF_MIN_MS), BACKOFF_MAX_MS);
  return { esperaMs, proximoBackoffMs: Math.min(esperaMs * 2, BACKOFF_MAX_MS) };
}

const dormir = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

async function main(): Promise<void> {
  const aqui = fileURLToPath(import.meta.url);
  const ext = extname(aqui); // ".js" (build) ou ".ts" (tsx)
  const alvo = join(dirname(aqui), `index${ext}`);
  const execArgv = ext === ".ts" ? ["--import", "tsx"] : [];

  let parar = false;
  let filho: ChildProcess | null = null;
  const encerrar = (sinal: NodeJS.Signals) => {
    parar = true;
    filho?.kill(sinal);
  };
  process.on("SIGINT", () => encerrar("SIGINT"));
  process.on("SIGTERM", () => encerrar("SIGTERM"));

  let backoff = BACKOFF_MIN_MS;
  while (!parar) {
    const t0 = Date.now();
    console.log(`[supervisor] subindo worker (${alvo})`);
    const saida = await new Promise<{ codigo: number | null; sinal: NodeJS.Signals | null }>((resolve) => {
      filho = spawn(process.execPath, [...execArgv, alvo], { stdio: "inherit", env: process.env });
      filho.on("error", (err) => { console.error("[supervisor] erro ao subir:", err); resolve({ codigo: 1, sinal: null }); });
      filho.on("exit", (codigo, sinal) => resolve({ codigo, sinal }));
    });
    filho = null;
    if (parar) break;
    const { esperaMs, proximoBackoffMs } = proximaEspera({ codigo: saida.codigo, duracaoMs: Date.now() - t0 }, backoff);
    backoff = proximoBackoffMs;
    console.log(`[supervisor] worker saiu (codigo=${saida.codigo} sinal=${saida.sinal}); novo start em ${esperaMs}ms`);
    if (esperaMs > 0) await dormir(esperaMs);
  }
  console.log("[supervisor] encerrado");
}

// Só roda como programa (não ao ser importado pelos testes).
function rodandoComoPrograma(): boolean {
  try { return !!process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1]); }
  catch { return false; }
}
if (rodandoComoPrograma()) {
  main().catch((err) => { console.error("[supervisor] fatal:", err); process.exit(1); });
}
