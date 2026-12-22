from logging.config import fileConfig

from alembic import context

from app.db import engine

fileConfig(context.config.config_file_name)

# Set to the models' MetaData once the first table exists.
target_metadata = None

with engine.connect() as connection:
    context.configure(connection=connection, target_metadata=target_metadata)
    with context.begin_transaction():
        context.run_migrations()
