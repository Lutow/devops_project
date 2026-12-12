def test_list_empty(client):
    resp = client.get("/tasks")
    assert resp.status_code == 200
    assert resp.json() == []


def test_create_and_get(client):
    resp = client.post("/tasks", json={"title": "write pipeline"})
    assert resp.status_code == 201
    task = resp.json()
    assert task["title"] == "write pipeline"
    assert task["done"] is False

    resp = client.get(f"/tasks/{task['id']}")
    assert resp.status_code == 200
    assert resp.json() == task


def test_update(client):
    task_id = client.post("/tasks", json={"title": "a"}).json()["id"]
    resp = client.patch(f"/tasks/{task_id}", json={"done": True})
    assert resp.status_code == 200
    assert resp.json()["done"] is True
    assert resp.json()["title"] == "a"


def test_delete(client):
    task_id = client.post("/tasks", json={"title": "a"}).json()["id"]
    assert client.delete(f"/tasks/{task_id}").status_code == 204
    assert client.get(f"/tasks/{task_id}").status_code == 404


def test_not_found(client):
    assert client.get("/tasks/999").status_code == 404
    assert client.patch("/tasks/999", json={"done": True}).status_code == 404
    assert client.delete("/tasks/999").status_code == 404


def test_validation_error(client):
    assert client.post("/tasks", json={"title": ""}).status_code == 422
    assert client.post("/tasks", json={}).status_code == 422
