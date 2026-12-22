"""Needs PostgreSQL with migrations applied: alembic upgrade head"""

import zipfile

import pytest
from fastapi.testclient import TestClient

from app import db
from app.import_usda import load
from app.main import app

client = TestClient(app)
IDS = ["900000001", "900000002", "900000003"]


def write_zip(path, energy_unit="KCAL"):
    files = {
        "nutrient.csv": f'"id","name","unit_name"\n"1008","Energy","{energy_unit}"\n',
        "food.csv": '"fdc_id","data_type","description"\n'
        '"900000001","sr_legacy_food","Zzqtest rice, cooked"\n'
        '"900000002","foundation_food","Zzqtest 100% juice"\n'
        '"900000003","sub_sample_food","Zzqtest lab sample"\n',
        "food_nutrient.csv": '"fdc_id","nutrient_id","amount"\n'
        '"900000001","1008","130"\n"900000001","1003","2.7"\n'
        '"900000001","1162",""\n"900000002","2047","45"\n',
    }
    with zipfile.ZipFile(path, "w") as archive:
        for name, text in files.items():
            archive.writestr(f"FoodData/{name}", text)
    return path


@pytest.fixture
def imported(tmp_path):
    path = write_zip(tmp_path / "usda.zip")
    with db.engine.begin() as connection:
        load(connection, path)
        assert load(connection, path) == 2  # importing twice must not duplicate
    yield
    with db.engine.begin() as connection:
        connection.execute(db.food.delete().where(db.food.c.source_id.in_(IDS)))


def search(q, **params):
    response = client.get("/api/v1/foods", params={"q": q, **params})
    assert response.status_code == 200
    return response.json()


def test_search_returns_per_100g_and_omits_unmeasured(imported):
    body = search("cooked ZZQTEST")
    assert body["total"] == 1
    assert body["items"][0]["per_100g"] == {"energy_kcal": 130.0, "protein_g": 2.7}


def test_energy_fallback_wildcards_and_paging(imported):
    juice = search("zzqtest 100%")["items"]
    assert [f["per_100g"] for f in juice] == [{"energy_kcal": 45.0}]
    assert search("zzqtest _")["total"] == 0
    assert search("zzqtest ice")["total"] == 0  # not the middle of "rice" or "juice"
    page = search("zzqtest", limit=1, offset=1)
    assert (page["total"], len(page["items"])) == (2, 1)


def test_rejects_short_query_and_wrong_units(tmp_path):
    assert client.get("/api/v1/foods?q=a").status_code == 422
    with db.engine.begin() as connection, pytest.raises(ValueError, match="energy_kcal"):
        load(connection, write_zip(tmp_path / "bad.zip", energy_unit="kJ"))
