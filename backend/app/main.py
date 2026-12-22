import logging

from fastapi import FastAPI
from fastapi.responses import JSONResponse
from sqlalchemy import text
from sqlalchemy.exc import SQLAlchemyError

from app import db, foods

app = FastAPI(title="Nutriwise API")
app.include_router(foods.router)


@app.get("/api/v1/health", responses={503: {"description": "Database unreachable"}})
def health():
    try:
        with db.engine.connect() as connection:
            connection.execute(text("SELECT 1"))
    except SQLAlchemyError as error:
        # Type only: driver messages can include connection details.
        logging.getLogger(__name__).error("Database check failed: %s", type(error).__name__)
        return JSONResponse({"status": "error", "database": "unreachable"}, status_code=503)
    return {"status": "ok", "database": "ok"}
