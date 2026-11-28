@echo off
REM Roda o worker agora, nesta janela (Ctrl+C encerra). O supervisor reinicia sozinho se ele cair ou for reciclado.
cd /d "%~dp0"
node dist\supervisor.js
pause
