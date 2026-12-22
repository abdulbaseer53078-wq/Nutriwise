"""Load USDA FoodData Central CSV zips: python -m app.import_usda <zip> [<zip> ...]"""

import csv
import io
import math
import sys
import zipfile
from collections import defaultdict

from sqlalchemy.dialects.postgresql import insert

from app import db

SOURCE = "usda_fdc"
DATA_TYPES = {"sr_legacy_food", "foundation_food"}

# Key (ending in its unit) -> FDC nutrient ids, best first.
NUTRIENTS = {
    "energy_kcal": (1008, 2048, 2047),
    "protein_g": (1003,),
    "fat_g": (1004,),
    "carbohydrate_g": (1005, 1050),
    "fiber_g": (1079,),
    "sugars_g": (2000, 1063),
    "saturated_fat_g": (1258,),
    "vitamin_a_ug": (1106,),
    "vitamin_c_mg": (1162,),
    "vitamin_d_ug": (1114,),
    "vitamin_e_mg": (1109,),
    "vitamin_k_ug": (1185,),
    "thiamin_mg": (1165,),
    "riboflavin_mg": (1166,),
    "niacin_mg": (1167,),
    "vitamin_b6_mg": (1175,),
    "folate_ug": (1177,),
    "vitamin_b12_ug": (1178,),
    "calcium_mg": (1087,),
    "iron_mg": (1089,),
    "magnesium_mg": (1090,),
    "phosphorus_mg": (1091,),
    "potassium_mg": (1092,),
    "sodium_mg": (1093,),
    "zinc_mg": (1095,),
    "copper_mg": (1098,),
    "manganese_mg": (1101,),
    "selenium_ug": (1103,),
}


def _rows(archive: zipfile.ZipFile, filename: str):
    matches = [n for n in archive.namelist() if n.rsplit("/", 1)[-1] == filename]
    if len(matches) != 1:
        raise ValueError(f"expected one {filename} in the zip, found {len(matches)}")
    with archive.open(matches[0]) as raw:
        yield from csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig", newline=""))


def _check_units(archive: zipfile.ZipFile) -> None:
    units = {int(r["id"]): r["unit_name"].upper() for r in _rows(archive, "nutrient.csv")}
    for key, ids in NUTRIENTS.items():
        expected = key.rsplit("_", 1)[1].upper()
        for nutrient_id in ids:
            if units.get(nutrient_id, expected) != expected:
                raise ValueError(f"{key}: nutrient {nutrient_id} is in {units[nutrient_id]}")


def load(connection, path) -> int:
    """Insert or update every food in one zip. Returns the number of foods."""
    with zipfile.ZipFile(path) as archive:
        _check_units(archive)
        names = {
            row["fdc_id"]: row["description"]
            for row in _rows(archive, "food.csv")
            if row["data_type"] in DATA_TYPES
        }
        wanted = {i for ids in NUTRIENTS.values() for i in ids}
        amounts = defaultdict(dict)
        for row in _rows(archive, "food_nutrient.csv"):
            nutrient_id = int(row["nutrient_id"])
            if row["fdc_id"] in names and nutrient_id in wanted and row["amount"]:
                amount = float(row["amount"])
                if math.isfinite(amount) and amount >= 0:
                    amounts[row["fdc_id"]][nutrient_id] = amount

    for fdc_id, name in names.items():
        statement = insert(db.food).values(source=SOURCE, source_id=fdc_id, name=name)
        food_id = connection.execute(
            statement.on_conflict_do_update(
                constraint="uq_food_source", set_={"name": name}
            ).returning(db.food.c.id)
        ).scalar_one()
        connection.execute(
            db.food_nutrient.delete().where(db.food_nutrient.c.food_id == food_id)
        )
        values = []
        for key, ids in NUTRIENTS.items():
            found = next((i for i in ids if i in amounts[fdc_id]), None)
            if found is not None:
                values.append(
                    {"food_id": food_id, "nutrient": key, "amount": amounts[fdc_id][found]}
                )
        if values:
            connection.execute(db.food_nutrient.insert(), values)
    return len(names)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    for zip_path in sys.argv[1:]:
        with db.engine.begin() as connection:
            print(f"{zip_path}: {load(connection, zip_path)} foods")
