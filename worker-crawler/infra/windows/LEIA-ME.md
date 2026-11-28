# Worker de backfill no Windows

Roda o crawler só sobre o estoque antigo (`origem = 'backfill'`), sem disputar fila com as VPS.
Reinicia sozinho (memória/tempo) e sobe junto com a máquina.

## Instalar (uma vez)
1. Instale o **Node 20+** (https://nodejs.org, versão LTS) e confirme com `node -v`.
2. Descompacte o pacote, por exemplo em `C:\precatorio-worker`.
3. Copie `.env.windows.example` para `.env` (na pasta raiz do pacote) e preencha as credenciais que receber.
4. No PowerShell **como Administrador**, dentro da pasta:
   ```
   npm ci --omit=dev
   powershell -ExecutionPolicy Bypass -File infra\windows\instalar-tarefa.ps1
   ```
   A tarefa `precatorio-worker` passa a subir com o Windows e já inicia agora.

## Conferir
- `schtasks /Query /TN precatorio-worker /V /FO LIST` (Estado: Em execução).
- Para ver o log, rode uma vez manualmente na pasta: `node dist\supervisor.js` (Ctrl+C encerra).

## Parar / remover
- Parar: `schtasks /End /TN precatorio-worker`
- Remover: `schtasks /Delete /TN precatorio-worker /F` (e apagar a pasta)
- No fim do uso, quem passou as credenciais deve trocá-las.

## Regras
- O servidor só precisa de **saída** para a internet (Supabase e e-SAJ). Não abra portas.
- Não instale nada além do Node. O pacote não contém segredos.
