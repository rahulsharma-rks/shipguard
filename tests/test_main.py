from fastapi.testclient import TestClient

from app.main import app

client = TestClient(app)


def test_health():
    assert client.get("/health").json() == {"status": "ok"}


def test_item():
    assert client.get("/items/1").json() == {"id": 1}


def test_bad_id_is_rejected():
    assert client.get("/items/abc").status_code == 422