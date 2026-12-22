import re
from typing import Annotated

from fastapi import APIRouter, Query
from sqlalchemy import func, select

from app import db

router = APIRouter(prefix="/api/v1/foods", tags=["foods"])


@router.get("")
def search_foods(
    q: Annotated[str, Query(min_length=2, max_length=100)],
    limit: Annotated[int, Query(ge=1, le=50)] = 20,
    offset: Annotated[int, Query(ge=0, le=10_000)] = 0,
):
    """Foods with words starting with each word of q. Nutrient amounts are per 100 g."""
    words = q.split()[:8]
    if not words:
        return {"total": 0, "items": []}
    # shortcut: regex scan, fine for USDA's ~8k foods; add a pg_trgm index when it grows.
    # \m anchors to a word start, so "dal" does not match "medallion".
    matches = [
        db.food.c.name.regexp_match((r"\m" if word[0].isalnum() else "") + re.escape(word), "i")
        for word in words
    ]
    # Rank "Egg, whole" and "Eggs, ..." above "Eggplant" for "egg".
    first = "^" + re.escape(words[0]) + (r"(e?s)?\M" if words[0][-1].isalnum() else "")
    starts_with = db.food.c.name.regexp_match(first, "i")
    with db.engine.connect() as connection:
        total = connection.scalar(select(func.count()).select_from(db.food).where(*matches))
        foods = connection.execute(
            select(db.food)
            .where(*matches)
            .order_by(starts_with.desc(), func.length(db.food.c.name), db.food.c.name, db.food.c.id)
            .limit(limit)
            .offset(offset)
        ).all()
        nutrients = connection.execute(
            select(db.food_nutrient).where(
                db.food_nutrient.c.food_id.in_([f.id for f in foods])
            )
        ).all()
    per_food = {f.id: {} for f in foods}
    for row in nutrients:
        per_food[row.food_id][row.nutrient] = row.amount
    return {
        "total": total,
        "items": [{**f._asdict(), "per_100g": per_food[f.id]} for f in foods],
    }
