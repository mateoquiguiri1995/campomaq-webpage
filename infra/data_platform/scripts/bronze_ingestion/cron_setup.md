# On-Prem Bronze Ingestion — Scheduler Setup

`run.py` reads the ERP tables from SQL Server and upserts them into the
Supabase `bronze` schema. It must run on a Windows machine that can reach the
SQL Server (today: the server itself, `SERVER-ANFIBIUS\SQLANFIBIUS`).

## Prerequisites

1. Python 3.11
2. Microsoft **ODBC Driver 17 or 18 for SQL Server** (check with
   `Get-OdbcDriver -Name "*SQL Server*"` in PowerShell)
3. Dependencies: `pip install -r scripts\bronze_ingestion\requirements.txt`
4. A `.env` file in `infra\data_platform\` (the working directory) with:

| Variable | Required | Description |
|---|---|---|
| `SQLSERVER_URI` | yes | SQLAlchemy URI for the source SQL Server |
| `DATABASE_URL` | yes | Supabase Postgres connection string (psycopg2) |
| `ETL_ENV` | no | Defaults to `dev` |
| `ETL_LOG_LEVEL` | no | Defaults to `INFO` |

### `SQLSERVER_URI` examples

Windows authentication (no password; the scheduled task's Windows account must
have access to the database). The named instance is passed through
`odbc_connect`, URL-encoded:

```
SQLSERVER_URI=mssql+pyodbc:///?odbc_connect=DRIVER%3D%7BODBC+Driver+17+for+SQL+Server%7D%3BSERVER%3DSERVER-ANFIBIUS%5CSQLANFIBIUS%3BDATABASE%3D<DB_NAME>%3BTrusted_Connection%3Dyes%3BEncrypt%3Dyes%3BTrustServerCertificate%3Dyes
```

This decodes to
`DRIVER={ODBC Driver 17 for SQL Server};SERVER=SERVER-ANFIBIUS\SQLANFIBIUS;DATABASE=<DB_NAME>;Trusted_Connection=yes;Encrypt=yes;TrustServerCertificate=yes`.
Use `ODBC+Driver+18+for+SQL+Server` if that is the driver installed.

SQL authentication (needs a SQL login on the instance):

```
SQLSERVER_URI=mssql+pymssql://<user>:<password>@<host>:<port>/<DB_NAME>
```

Note: restoring or copying a database to a new server does **not** copy the
server-level logins. If a SQL login stops working after a server move, recreate
it on the new instance and remap the database user:
`ALTER USER [<user>] WITH LOGIN = [<user>];`

### Test the connections

From `infra\data_platform`:

```
python -c "import sys; sys.path.insert(0,'packages'); from campomaq_etl.common.db import *; import pandas as pd; print(pd.read_sql('SELECT @@SERVERNAME s, DB_NAME() d', get_sqlserver_engine())); get_supabase_connection(); print('supabase ok')"
```

## Modes

```
python scripts\bronze_ingestion\run.py                      # incremental: all tables
python scripts\bronze_ingestion\run.py --transactional      # incremental: date-filtered tables only
python scripts\bronze_ingestion\run.py --dimension          # products + stock only (full extract)
python scripts\bronze_ingestion\run.py --start-date 2023-01-01 --end-date 2026-05-13   # backfill
```

- **Full-extract tables:** products, stock (read entirely on every run).
- **Date-filtered tables:** kardex, sales, sales_detail, credit_notes.
- **Incremental window:** from the last successful run's `data_end_at`
  (from run tracking in Supabase) minus 5 minutes, up to now. It is turned
  into UTC-5 local dates for the SQL Server query and split into 30-day
  chunks. After an outage the next run catches up on its own, so no backfill
  is needed.
- `--dimension` runs are tracked under the job name
  `bronze_ingestion_dimension`. Every other mode is tracked as
  `bronze_ingestion`.

## Install on the server

The server only needs the `infra\data_platform` folder, at
`C:\campomaq\data_platform`. [uv](https://docs.astral.sh/uv/) installs Python
3.11.8 and the dependencies into `.venv`:

```powershell
powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
# reopen PowerShell
cd C:\campomaq\data_platform
uv sync
# create .env (see above), then test:
scripts\bronze_ingestion\run_bronze.bat
Get-Content logs\bronze_log.txt -Tail 30
```

`run_bronze.bat` sets `PYTHONPATH=packages`, runs `run.py` with
`.venv\Scripts\python.exe`, and appends all output to `logs\bronze_log.txt`.

## Windows Task Scheduler — every 5 minutes

Run in an elevated PowerShell on the server:

```powershell
$dir = "C:\campomaq\data_platform"

$action  = New-ScheduledTaskAction -Execute "$dir\scripts\bronze_ingestion\run_bronze.bat" `
  -WorkingDirectory $dir
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
  -RepetitionInterval (New-TimeSpan -Minutes 5)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
  -ExecutionTimeLimit (New-TimeSpan -Hours 2) -StartWhenAvailable

Register-ScheduledTask -TaskName "campomaq_bronze_ingestion" `
  -Action $action -Trigger $trigger -Settings $settings `
  -User "$env:USERDOMAIN\$env:USERNAME" -Password (Read-Host "Windows password") `
  -RunLevel Highest
```

- `-MultipleInstances IgnoreNew` stops runs from overlapping when one takes
  longer than 5 minutes, such as the first catch-up run after downtime.
- Registering with a user and password runs the task whether or not that user
  is logged on. With Windows auth, that account is the one SQL Server sees.
- Run it now and check: `Start-ScheduledTask campomaq_bronze_ingestion`, then
  `Get-Content "$dir\logs\bronze_log.txt" -Tail 30`.

## Notes

- `.env` is loaded from the working directory via `python-dotenv`.
- If a run fails, it is marked failed in run tracking, and the next scheduled
  run retries from the last successful window.
