// FOR-237 — testes das peças PURAS do OCR melhorado (votação entre variantes + ajuste de
// dicionário). `solveCaptcha` em si (convert/tesseract de verdade) não tem teste automatizado — foi
// validado ao vivo contra imagens reais do captcha, conferindo pelo MD5 público de cada uma (nunca
// usado como tabela de respostas em produção), mesmo método da sessão FOR-102. Ver plan.md da
// sessão FOR-237 pros números medidos (~73% de acerto por imagem, ante ~50-67% antes).
import { test } from "node:test";
import assert from "node:assert/strict";
import { levenshtein, ajustarParaDicionario, votoMaisComum } from "./captcha.js";

test("levenshtein: strings iguais = distância 0", () => {
  assert.equal(levenshtein("screw", "screw"), 0);
});

test("levenshtein: 1 caractere a mais (o erro real visto numa consulta de produção)", () => {
  assert.equal(levenshtein("screws", "screw"), 1);
});

test("levenshtein: 1 substituição", () => {
  assert.equal(levenshtein("story", "stary"), 1);
});

test("levenshtein: strings totalmente diferentes ficam longe", () => {
  assert.ok(levenshtein("apple", "zebra") >= 4);
});

test("levenshtein: contra string vazia = o tamanho da outra", () => {
  assert.equal(levenshtein("", "abc"), 3);
  assert.equal(levenshtein("abc", ""), 3);
  assert.equal(levenshtein("", ""), 0);
});

test("ajustarParaDicionario: já é uma palavra do dicionário — devolve sem mudar", () => {
  assert.equal(ajustarParaDicionario("story"), "story");
});

test("ajustarParaDicionario: erro de 1 caractere a mais vira a palavra certa (caso real: screws -> screw)", () => {
  assert.equal(ajustarParaDicionario("screws"), "screw");
});

test("ajustarParaDicionario: lixo sem nada parecido no dicionário — devolve sem mudar (não force um match ruim)", () => {
  const lixo = "zzqxw";
  assert.equal(ajustarParaDicionario(lixo), lixo);
});

test("ajustarParaDicionario: string vazia ou com caractere fora de a-z não mexe", () => {
  assert.equal(ajustarParaDicionario(""), "");
  assert.equal(ajustarParaDicionario("abc123"), "abc123");
});

test("ajustarParaDicionario: palavra curta (<=5) só aceita distância 1, não 2 (achado da revisão: 'ab' virava 'abac')", () => {
  assert.equal(ajustarParaDicionario("ab"), "ab");
});

test("ajustarParaDicionario: palavra com mais de 8 letras (fora do dicionário, que só vai até 8) ainda pode casar com uma de 8 dentro da janela de distância", () => {
  assert.equal(ajustarParaDicionario("leightonx"), "leighton"); // 9 letras, 1 a mais que "leighton" (8)
});

test("ajustarParaDicionario: lixo comprido sem nada parecido (nem dentro da janela) não mexe", () => {
  const lixo = "xyzxyzxyzxyz";
  assert.equal(ajustarParaDicionario(lixo), lixo);
});

test("votoMaisComum: maioria simples vence", () => {
  assert.equal(votoMaisComum(["story", "story", "stary"]), "story");
});

test("votoMaisComum: empate — fica com a primeira que apareceu (desempate estável)", () => {
  assert.equal(votoMaisComum(["aaa", "bbb"]), "aaa");
});

test("votoMaisComum: lista de 1 só devolve ela mesma", () => {
  assert.equal(votoMaisComum(["sozinho"]), "sozinho");
});

test("votoMaisComum: ignora leituras vazias — não deixa \"\" vencer por maioria (achado da revisão)", () => {
  assert.equal(votoMaisComum(["", "", "story"]), "story");
  assert.equal(votoMaisComum(["story", "", "stary"]), "story");
});

test("votoMaisComum: todas as leituras vazias — não tem o que votar, devolve vazio mesmo", () => {
  assert.equal(votoMaisComum(["", "", ""]), "");
});

test("votoMaisComum: lista vazia (nenhuma variante rodou) não lança", () => {
  assert.equal(votoMaisComum([]), "");
});
