# Worker de backfill no Windows

Roda o crawler só sobre o estoque antigo (`origem = 'backfill'`), sem disputar fila com as VPS.
Não há `.exe`: é Node.js. Basta instalar o Node uma vez e dar dois cliques nos `.bat`.

## Instalar (uma vez)
1. Instale o **Node 20+ (LTS)**: https://nodejs.org . Confirme em um terminal: `node -v`.
2. Descompacte o zip, por exemplo em `C:\precatorio-worker`.
3. Se a pasta não tiver um arquivo `.env`, copie `.env.windows.example` para `.env` e preencha as credenciais que recebeu.
4. Dê dois cliques em **instalar.bat** (baixa as dependências, leva ~1 min).

## Rodar
- **Teste (nesta janela, vê o log):** dois cliques em **iniciar.bat**. Ctrl+C encerra.
  Primeiro rode assim e confira 1 ou 2 lotes: `[batch] claimed=25 ok=...`.
- **Definitivo (sobe com o Windows):** botão direito em **instalar-tarefa.bat** > *Executar como administrador*.

## Parar / remover
- Parar: `schtasks /End /TN precatorio-worker`
- Remover: `schtasks /Delete /TN precatorio-worker /F` e apague a pasta.
- No fim do uso, troque as credenciais.

## Regras
- O servidor só precisa de **saída** para a internet (Supabase e e-SAJ). Não abra portas.
- Reinicia sozinho a cada 24 h ou ao passar de 1,2 GB de memória, e se o processo cair.
