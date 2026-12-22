import os

from sqlalchemy import (
    Column,
    Float,
    ForeignKey,
    Integer,
    MetaData,
    Table,
    Text,
    UniqueConstraint,
    create_engine,
)

# The default matches docker-compose.yml and is for local development only.
DATABASE_URL = os.getenv(
    "DATABASE_URL",
    "postgresql+psycopg://nutriwise:nutriwise_dev@127.0.0.1:5432/nutriwise",
)

engine = create_engine(DATABASE_URL, connect_args={"connect_timeout": 3})

metadata = MetaData()

food = Table(
    "food",
    metadata,
    Column("id", Integer, primary_key=True),
    Column("source", Text, nullable=False),
    Column("source_id", Text, nullable=False),
    Column("name", Text, nullable=False),
    UniqueConstraint("source", "source_id", name="uq_food_source"),
)

# Amounts are per 100 g. A missing row means "not measured", never zero.
food_nutrient = Table(
    "food_nutrient",
    metadata,
    Column("food_id", ForeignKey("food.id", ondelete="CASCADE"), primary_key=True),
    Column("nutrient", Text, primary_key=True),
    Column("amount", Float, nullable=False),
)
