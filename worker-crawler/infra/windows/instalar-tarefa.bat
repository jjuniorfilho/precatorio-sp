@echo off
REM Registra o worker para iniciar com o Windows. Clique com o botao direito > "Executar como administrador".
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "infra\windows\instalar-tarefa.ps1" -Pasta "%~dp0."
pause
