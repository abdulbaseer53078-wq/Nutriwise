from logging.config import fileConfig

from alembic import context

from app.db import engine, metadata

fileConfig(context.config.config_file_name)

target_metadata = metadata

with engine.connect() as connection:
    context.configure(connection=connection, target_metadata=target_metadata)
    with context.begin_transaction():
        context.run_migrations()
