"""food and food_nutrient tables"""

import sqlalchemy as sa
from alembic import op

revision = "0001"
down_revision = None


def upgrade() -> None:
    op.create_table(
        "food",
        sa.Column("id", sa.Integer, primary_key=True),
        sa.Column("source", sa.Text, nullable=False),
        sa.Column("source_id", sa.Text, nullable=False),
        sa.Column("name", sa.Text, nullable=False),
        sa.UniqueConstraint("source", "source_id", name="uq_food_source"),
    )
    op.create_table(
        "food_nutrient",
        sa.Column(
            "food_id",
            sa.Integer,
            sa.ForeignKey("food.id", ondelete="CASCADE"),
            primary_key=True,
        ),
        sa.Column("nutrient", sa.Text, primary_key=True),
        sa.Column("amount", sa.Float, nullable=False),
    )


def downgrade() -> None:
    op.drop_table("food_nutrient")
    op.drop_table("food")
