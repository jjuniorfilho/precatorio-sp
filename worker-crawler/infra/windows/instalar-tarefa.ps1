# Registra o worker como tarefa agendada do Windows: sobe SOZINHO quando a maquina liga
# (antes de qualquer login) e o supervisor o mantem de pe / reinicia a cada reciclagem.
# ATENCAO: este arquivo deve conter so ASCII (o PowerShell 5.1 le .ps1 sem BOM como ANSI e quebra com acentos).
# Uso: dois cliques em instalar-tarefa.bat (como Administrador) na pasta do worker, ou:
#   powershell -ExecutionPolicy Bypass -File infra\windows\instalar-tarefa.ps1
# Remover:  schtasks /Delete /TN "precatorio-worker" /F
param(
  [string]$Pasta = (Resolve-Path "$PSScriptRoot\..\..").Path,
  [string]$Nome = "precatorio-worker"
)
$node = (Get-Command node -ErrorAction Stop).Source
if (-not (Test-Path "$Pasta\dist\supervisor.js")) { throw "dist\supervisor.js nao existe em $Pasta - rode npm run build antes." }
if (-not (Test-Path "$Pasta\.env")) { throw ".env nao existe em $Pasta - crie a partir de .env.windows.example." }

$acao = New-ScheduledTaskAction -Execute $node -Argument "dist\supervisor.js" -WorkingDirectory $Pasta
$gatilho = New-ScheduledTaskTrigger -AtStartup
$conf = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
  -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable
Register-ScheduledTask -TaskName $Nome -Action $acao -Trigger $gatilho -Settings $conf `
  -User "SYSTEM" -RunLevel Highest -Force | Out-Null
Start-ScheduledTask -TaskName $Nome
Write-Host "OK: tarefa '$Nome' registrada e iniciada. Pasta: $Pasta"
Write-Host "Ver estado: schtasks /Query /TN $Nome /V /FO LIST"
