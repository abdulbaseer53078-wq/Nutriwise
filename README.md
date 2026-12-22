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

App, from `mobile/` (Flutter 3.44.6):

```powershell
flutter run
```

The default API address (`http://10.0.2.2:8000`) works from the Android emulator. For the iOS simulator add `--dart-define=API_URL=http://127.0.0.1:8000`.
