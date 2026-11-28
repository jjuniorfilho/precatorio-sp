import { test } from "node:test";
import assert from "node:assert/strict";
import { motivoReciclar } from "./reciclar.js";
import { proximaEspera } from "./supervisor.js";

const MB = 1024 * 1024;
const H = 3_600_000;

test("reciclar: abaixo dos limites não recicla", () => {
  assert.equal(motivoReciclar({ rssBytes: 500 * MB, uptimeMs: 2 * H }, { maxRssMb: 1200, maxUptimeHours: 24 }), null);
});
test("reciclar: memória acima do limite", () => {
  assert.match(motivoReciclar({ rssBytes: 1300 * MB, uptimeMs: H }, { maxRssMb: 1200, maxUptimeHours: 24 })!, /memória/);
});
test("reciclar: uptime acima do limite", () => {
  assert.match(motivoReciclar({ rssBytes: 100 * MB, uptimeMs: 25 * H }, { maxRssMb: 1200, maxUptimeHours: 24 })!, /uptime/);
});
test("reciclar: 0 desliga cada limite", () => {
  assert.equal(motivoReciclar({ rssBytes: 9000 * MB, uptimeMs: 99 * H }, { maxRssMb: 0, maxUptimeHours: 0 }), null);
});

test("supervisor: saída 0 sobe na hora", () => {
  assert.deepEqual(proximaEspera({ codigo: 0, duracaoMs: 1000 }, 16_000), { esperaMs: 0, proximoBackoffMs: 2000 });
});
test("supervisor: crash rápido dobra o backoff até 60s", () => {
  let b = 2000; const esperas: number[] = [];
  for (let i = 0; i < 7; i++) { const r = proximaEspera({ codigo: 1, duracaoMs: 500 }, b); esperas.push(r.esperaMs); b = r.proximoBackoffMs; }
  assert.deepEqual(esperas, [2000, 4000, 8000, 16000, 32000, 60000, 60000]);
});
test("supervisor: crash depois de rodar bem zera o backoff", () => {
  assert.deepEqual(proximaEspera({ codigo: 1, duracaoMs: 10 * 60_000 }, 32_000), { esperaMs: 2000, proximoBackoffMs: 2000 });
});

import { formatarLogJob, formatarLogLote } from "./joblog.js";
test("joblog: linha do job com duração e gap", () => {
  const l = formatarLogJob({ lane: 2, seed: "0000001-00.2020.8.26.0100", status: "ok", inicioMs: Date.parse("2026-11-28T15:00:10.000Z"), fimMs: Date.parse("2026-11-28T15:00:12.500Z"), fimAnteriorMs: Date.parse("2026-11-28T15:00:09.700Z") });
  assert.match(l, /^2026-11-28T15:00:12.500Z \[job\] lane=2 seed=0000001-00.2020.8.26.0100 status=ok /);
  assert.match(l, /dur_ms=2500 gap_ms=300$/);
});
test("joblog: primeiro job da raia não tem gap e lote traz início/fim", () => {
  assert.match(formatarLogJob({ lane: 1, seed: "x", status: "fail", inicioMs: 1000, fimMs: 2000 }), /gap_ms=-$/);
  const b = formatarLogLote({ claimed: 25, ok: 24, erro: 1, inicioMs: Date.parse("2026-11-28T15:00:00.000Z"), fimMs: Date.parse("2026-11-28T15:03:00.000Z"), fimLoteAnteriorMs: Date.parse("2026-11-28T14:59:58.000Z") });
  assert.match(b, /\[batch\] claimed=25 ok=24 erro=1 \(180000ms\) inicio=2026-11-28T15:00:00.000Z fim=2026-11-28T15:03:00.000Z gap_lote_ms=2000$/);
});
