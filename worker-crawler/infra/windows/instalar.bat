@echo off
REM Passo 1 (uma vez): instala as dependencias. Precisa do Node 20+ (https://nodejs.org, LTS).
cd /d "%~dp0"
where node >nul 2>nul || (echo Node.js nao encontrado. Instale o Node 20 LTS e rode de novo. & pause & exit /b 1)
if not exist ".env" (echo Falta o arquivo .env nesta pasta. Copie .env.windows.example para .env e preencha. & pause & exit /b 1)
call npm ci --omit=dev
echo.
echo Pronto. Para rodar agora: iniciar.bat   ^|   Para iniciar com o Windows: instalar-tarefa.bat (como Administrador)
pause
