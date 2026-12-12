@echo off
rem Runs bronze ingestion with the project's .venv and appends output to logs\bronze_log.txt.
rem Extra arguments are passed through to run.py (e.g. --dimension).
cd /d "%~dp0..\.."
if not exist logs mkdir logs
set PYTHONPATH=packages
echo ===== %date% %time% ===== >> logs\bronze_log.txt
.venv\Scripts\python.exe scripts\bronze_ingestion\run.py %* >> logs\bronze_log.txt 2>&1
