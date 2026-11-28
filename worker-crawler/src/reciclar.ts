// Auto-reciclagem do worker: o processo SAI (código 0) entre dois lotes quando a memória ou o
// tempo de vida passam do limite, e o supervisor (src/supervisor.ts, pm2 ou systemd) sobe outro.
// Existe porque o worker comum vaza ~12 MB/h (medido em 24-26/11/2026) e sem isso chega a ~1,9 GB.
// Sair ENTRE lotes (nunca no meio) evita jobs presos em "processando".

export interface LimitesReciclagem {
  /** RSS máximo em MB; 0 desliga. */
  maxRssMb: number;
  /** Tempo de vida máximo em horas; 0 desliga. */
  maxUptimeHours: number;
}

/** Motivo para reciclar agora, ou null. */
export function motivoReciclar(
  uso: { rssBytes: number; uptimeMs: number },
  lim: LimitesReciclagem,
): string | null {
  if (lim.maxRssMb > 0 && uso.rssBytes > lim.maxRssMb * 1024 * 1024) {
    return `memória ${Math.round(uso.rssBytes / 1048576)}MB > limite ${lim.maxRssMb}MB`;
  }
  if (lim.maxUptimeHours > 0 && uso.uptimeMs > lim.maxUptimeHours * 3_600_000) {
    return `uptime ${(uso.uptimeMs / 3_600_000).toFixed(1)}h > limite ${lim.maxUptimeHours}h`;
  }
  return null;
}
