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
