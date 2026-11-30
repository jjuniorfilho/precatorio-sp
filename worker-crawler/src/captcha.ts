// FOR-102/FOR-237 — OCR do captcha da "Pesquisa dos Precatórios e Pagamentos" (TJSP).
// São 191 imagens estáticas (Captcha/images/1.jpg..191.jpg, 140x39, texto simples com
// ruído de pontos), sempre uma palavra em inglês.
//
// FOR-237: o pipeline original (1 variante de pré-processamento, 1 leitura) acertava ~50-67% por
// imagem (medido contra amostras reais, conferindo pelo MD5 público do captcha — nunca usado como
// tabela de respostas em produção, só pra medir a taxa de acerto do OCR). Agora: roda 3 variantes de
// pré-processamento (`VARIANTES`, abaixo) em paralelo, vota no resultado mais comum entre elas e
// ajusta o vencedor pra palavra mais próxima de um dicionário geral de inglês (corrige erros de
// 1-2 caracteres, ex.: "screws" -> "screw" — confirmado numa consulta real que só errou por isso).
// Medido contra 30 imagens reais (mesmo método): ~73% de acerto por imagem, ante ~50-67% antes.
// Ainda sem garantia — o chamador (pagamentos-tjsp.ts) continua pedindo uma imagem nova e tentando
// de novo em caso de rejeição (agora bem mais barato: FOR-237 também fez o chamador descobrir a
// rejeição no cliente, sem esperar a navegação).
//
// Depende dos binários de sistema `convert` (ImageMagick) e `tesseract` (Tesseract OCR
// + pacote de idioma `eng`) já instalados na VPS — mesmo padrão do projeto de usar CLIs
// de sistema (ex.: pdftotext no pipeline DEPRE) em vez de libs Node pesadas.
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CAPTCHA_DICT_WORDS } from "./captcha-dict.js";

const execFileAsync = promisify(execFile);

// As 3 variantes de pré-processamento com melhor desempenho isolado numa amostra de 30 imagens
// reais (de 5 testadas) — a variante "a" é o pipeline original da FOR-102, mantido por
// compatibilidade/comparação; "c" e "e" generalizaram melhor nas bordas do texto.
const VARIANTES: Record<string, readonly string[]> = {
  a: ["-colorspace", "gray", "-despeckle", "-despeckle", "-resize", "600%", "-threshold", "55%"],
  c: ["-colorspace", "gray", "-despeckle", "-resize", "800%", "-sharpen", "0x1", "-threshold", "60%"],
  e: ["-colorspace", "gray", "-negate", "-despeckle", "-negate", "-resize", "600%", "-threshold", "58%"],
};

async function preprocessar(raw: string, variante: string, out: string): Promise<void> {
  await execFileAsync("convert", [raw, ...VARIANTES[variante]!, out]);
}

async function ocrUmaVez(pngPath: string): Promise<string> {
  const { stdout } = await execFileAsync("tesseract", [
    pngPath, "stdout", "--psm", "8", "-l", "eng",
    "-c", "tessedit_char_whitelist=abcdefghijklmnopqrstuvwxyz",
  ]);
  return stdout.trim().toLowerCase();
}

/** Exportadas só pra teste unitário (captcha.test.ts) — o pipeline real sempre passa por
 * `solveCaptcha`, que faz o trabalho de I/O (convert/tesseract) que não dá pra testar sem os
 * binários instalados nem sem imagens reais (ver FOR-102/FOR-237: validado contra imagens reais,
 * conferindo pelo MD5 público, não em teste automatizado). */
export { levenshtein, ajustarParaDicionario, votoMaisComum };

/** Distância de Levenshtein (edição) entre duas strings curtas — só usado pra achar a palavra do
 * dicionário mais próxima de um palpite de OCR, nunca em laços grandes. */
function levenshtein(a: string, b: string): number {
  const dp = new Array(b.length + 1);
  for (let j = 0; j <= b.length; j++) dp[j] = j;
  for (let i = 1; i <= a.length; i++) {
    let prev = dp[0];
    dp[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const temp = dp[j];
      dp[j] = a[i - 1] === b[j - 1] ? prev : 1 + Math.min(prev, dp[j], dp[j - 1]);
      prev = temp;
    }
  }
  return dp[b.length];
}

let _porTamanho: Map<number, string[]> | null = null;
function indiceDicionarioPorTamanho(): Map<number, string[]> {
  if (!_porTamanho) {
    _porTamanho = new Map();
    for (const w of CAPTCHA_DICT_WORDS) {
      const arr = _porTamanho.get(w.length) ?? [];
      arr.push(w);
      _porTamanho.set(w.length, arr);
    }
  }
  return _porTamanho;
}

/** Quantos erros de 1 caractere aceitar antes de desistir de achar parecido, por tamanho do
 * palpite — numa palavra curta (<=5) um erro de 2 caracteres já é quase metade da palavra
 * (achado da revisão: "ab" virava "abac", distância 2 numa palavra de 2 letras). */
function distanciaMaximaAceita(tamanho: number): number {
  return tamanho <= 5 ? 1 : 2;
}

/** Ajusta `guess` pra palavra do dicionário geral de inglês mais próxima, olhando só palavras de
 * comprimento parecido (o dicionário tem ~75 mil palavras de 4-8 letras; pra um palpite de 6
 * letras isso ainda varre as ~75 mil de tamanho 4 a 8 — rápido, ~10ms medido, mas não é "sem
 * varrer o dicionário inteiro" como dizia a versão anterior deste comentário). Se `guess` já é
 * uma palavra do dicionário, ou nada está perto o bastante (ver `distanciaMaximaAceita`), devolve
 * `guess` sem mudar — o dicionário não tem flexões (plural, passado…), então um palpite CERTO
 * mas flexionado (ex.: "walked") pode não estar lá; melhor manter cru do que "corrigir" errado. */
function ajustarParaDicionario(guess: string): string {
  if (!guess || !/^[a-z]+$/.test(guess)) return guess;
  const porTamanho = indiceDicionarioPorTamanho();
  if (porTamanho.get(guess.length)?.includes(guess)) return guess;
  const limite = distanciaMaximaAceita(guess.length);
  let melhor = guess;
  let melhorDist = limite + 1; // só aceita até `limite`; mantém o palpite cru se nada entrar nisso
  for (let len = Math.max(1, guess.length - limite); len <= guess.length + limite; len++) {
    for (const w of porTamanho.get(len) ?? []) {
      const d = levenshtein(guess, w);
      if (d < melhorDist) {
        melhor = w;
        melhorDist = d;
        if (d === 0) return w;
      }
    }
  }
  return melhor;
}

/** Palpite mais votado entre as leituras das variantes (empate: a primeira que apareceu).
 * Ignora leituras vazias (tesseract não achou nada) — sem isso, 2 variantes vazias e 1 certa
 * elegiam "" (achado da revisão). Todas vazias → devolve "" mesmo (não tem o que votar). */
function votoMaisComum(guesses: readonly string[]): string {
  const validos = guesses.filter((g) => g !== "");
  if (validos.length === 0) return "";
  const contagem = new Map<string, number>();
  let melhor = validos[0]!;
  let melhorN = 0;
  for (const g of validos) {
    const n = (contagem.get(g) ?? 0) + 1;
    contagem.set(g, n);
    if (n > melhorN) {
      melhorN = n;
      melhor = g;
    }
  }
  return melhor;
}

/** Resolve o texto de uma imagem de captcha (JPEG cru): lê com até 3 pré-processamentos
 * diferentes (tolera 1 falhar; só propaga erro se todos falharem), vota no resultado mais comum
 * e ajusta pra palavra de dicionário mais próxima. Melhor palpite, sem garantia — ver cabeçalho
 * do arquivo. */
export async function solveCaptcha(imageBuffer: Buffer): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), "captcha-"));
  const raw = join(dir, "raw.jpg");
  try {
    await writeFile(raw, imageBuffer);
    const variantes = Object.keys(VARIANTES);
    // allSettled (não all): 1 variante falhando (ex.: convert sem conseguir escrever o PNG) não
    // pode derrubar a tentativa inteira — vota com as que deram certo (achado da revisão). Só
    // propaga erro se NENHUMA variante funcionou (nada pra votar mesmo).
    const resultados = await Promise.allSettled(
      variantes.map(async (v) => {
        const out = join(dir, `proc-${v}.png`);
        await preprocessar(raw, v, out);
        return ocrUmaVez(out);
      }),
    );
    const guesses = resultados.filter((r) => r.status === "fulfilled").map((r) => r.value);
    if (guesses.length === 0) {
      const erro = resultados.find((r) => r.status === "rejected") as PromiseRejectedResult | undefined;
      throw erro?.reason instanceof Error ? erro.reason : new Error("solveCaptcha: todas as variantes de OCR falharam");
    }
    return ajustarParaDicionario(votoMaisComum(guesses));
  } finally {
    await rm(dir, { recursive: true, force: true }).catch(() => {});
  }
}
