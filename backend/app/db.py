import os

from sqlalchemy import create_engine

# The default matches docker-compose.yml and is for local development only.
DATABASE_URL = os.getenv(
    "DATABASE_URL",
    "postgresql+psycopg://nutriwise:nutriwise_dev@127.0.0.1:5432/nutriwise",
)

engine = create_engine(DATABASE_URL, connect_args={"connect_timeout": 3})
