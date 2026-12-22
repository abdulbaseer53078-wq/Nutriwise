# Nutriwise

Personal nutrition tracking app for healthy adults (18+). It does not diagnose or recommend medical treatment.

- `mobile/` Flutter app (Android, iOS)
- `backend/` FastAPI modular monolith
- `docker-compose.yml` local PostgreSQL

## Run locally (PowerShell)

Database, from the repository root:

```powershell
docker compose up -d --wait
```

Backend, from `backend/` (Python 3.14):

```powershell
python -m venv .venv
.venv\Scripts\pip install -r requirements-dev.txt
.venv\Scripts\alembic upgrade head
.venv\Scripts\uvicorn app.main:app --reload
.venv\Scripts\pytest
```

API docs: http://127.0.0.1:8000/docs

## Food data

Food search uses [USDA FoodData Central](https://fdc.nal.usda.gov/download-datasets) (public domain, CC0). Download the Foundation Foods and SR Legacy CSV zips, then from `backend/`:

```powershell
.venv\Scripts\python -m app.import_usda <foundation.zip> <sr_legacy.zip>
```

Indian food data (IFCT 2017) is not included: it needs permission from ICMR-NIN.

The food diary is stored only on the device, encrypted. Android backup is off, so uninstalling the app deletes the diary.

App, from `mobile/` (Flutter 3.44.6):

```powershell
flutter run
```

The default API address (`http://10.0.2.2:8000`) works from the Android emulator. For the iOS simulator add `--dart-define=API_URL=http://127.0.0.1:8000`.
