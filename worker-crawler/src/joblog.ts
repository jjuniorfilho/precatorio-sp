// Log de tempo por job: início, fim, duração e o intervalo (gap) desde o fim do job anterior NA MESMA raia.
// Uma linha por job, com timestamps ISO em UTC, fácil de ler e de importar (campos chave=valor).
//   2026-11-28T15:07:09.478Z [job] lane=2 seed=0134805-47.2008.8.26.0053 status=ok inicio=...Z fim=...Z dur_ms=18234 gap_ms=412

export interface TempoJob {
  lane: number;      // 1-based, igual ao que vai para o admin
  seed: string;
  status: "ok" | "fail" | "skip";
  inicioMs: number;  // epoch ms
  fimMs: number;
  /** fim do job anterior nesta raia (epoch ms); undefined no primeiro job da raia. */
  fimAnteriorMs?: number;
}

export function formatarLogJob(t: TempoJob): string {
  const gap = t.fimAnteriorMs === undefined ? "-" : String(Math.max(0, t.inicioMs - t.fimAnteriorMs));
  return `${new Date(t.fimMs).toISOString()} [job] lane=${t.lane} seed=${t.seed} status=${t.status} ` +
    `inicio=${new Date(t.inicioMs).toISOString()} fim=${new Date(t.fimMs).toISOString()} ` +
    `dur_ms=${t.fimMs - t.inicioMs} gap_ms=${gap}`;
}

/** Linha do lote: início/fim e quanto o worker ficou parado desde o lote anterior (claim + espera). */
export function formatarLogLote(l: { claimed: number; ok: number; erro: number; inicioMs: number; fimMs: number; fimLoteAnteriorMs?: number }): string {
  const gap = l.fimLoteAnteriorMs === undefined ? "-" : String(Math.max(0, l.inicioMs - l.fimLoteAnteriorMs));
  return `${new Date(l.fimMs).toISOString()} [batch] claimed=${l.claimed} ok=${l.ok} erro=${l.erro} (${l.fimMs - l.inicioMs}ms) ` +
    `inicio=${new Date(l.inicioMs).toISOString()} fim=${new Date(l.fimMs).toISOString()} gap_lote_ms=${gap}`;
}
