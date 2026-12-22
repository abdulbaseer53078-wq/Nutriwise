from fastapi.testclient import TestClient
from sqlalchemy import create_engine

from app import db
from app.main import app

client = TestClient(app)


def test_health_ok():
    """Needs PostgreSQL running: docker compose up -d"""
    response = client.get("/api/v1/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok", "database": "ok"}


def test_health_reports_unreachable_database(monkeypatch):
    unreachable = create_engine(
        "postgresql+psycopg://nobody:nothing@127.0.0.1:1/none",
        connect_args={"connect_timeout": 1},
    )
    monkeypatch.setattr(db, "engine", unreachable)
    response = client.get("/api/v1/health")
    assert response.status_code == 503
    assert response.json() == {"status": "error", "database": "unreachable"}
