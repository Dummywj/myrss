from myrss.columns import COLUMN_GROUP_NAME, setup_column
from myrss.github_digest import GROUP_NAME, setup_feed


def test_managed_flags_for_system_collections(client, auth, db):
    column_sub, column_group, _ = setup_column(db, "modern-networking", owner_name="test")
    digest_sub, digest_group, _ = setup_feed(db, owner_name="test")
    db.commit()

    response = client.get("/api/v1/groups", headers=auth)
    assert response.status_code == 200
    groups = {item["id"]: (item["name"], item["managed"]) for item in response.json()["items"]}
    assert groups == {column_group.id: (COLUMN_GROUP_NAME, True), digest_group.id: (GROUP_NAME, True)}

    response = client.get("/api/v1/subscriptions", headers=auth)
    assert response.status_code == 200
    assert {item["id"]: item["managed"] for item in response.json()["items"]} == {
        column_sub.id: True,
        digest_sub.id: True,
    }


def _assert_conflict(response, code, detail):
    assert response.status_code == 409
    assert response.headers["content-type"] == "application/problem+json"
    assert response.json()["code"] == code
    assert response.json()["detail"] == detail


def test_managed_subscription_and_group_locks(client, auth, db):
    column_sub, column_group, _ = setup_column(db, "modern-networking", owner_name="test")
    db.commit()
    user_group = client.post("/api/v1/groups", headers=auth, json={"name": "普通"}).json()
    subscription_path = f"/api/v1/subscriptions/{column_sub.id}"
    group_path = f"/api/v1/groups/{column_group.id}"

    for target in (user_group["id"], None):
        _assert_conflict(
            client.patch(subscription_path, headers=auth, json={"group_id": target}),
            "managed_subscription",
            "系统托管的专栏或汇总订阅固定在默认分组，不能移动。",
        )

    response = client.patch(
        subscription_path,
        headers=auth,
        json={"group_id": column_group.id, "paused": True},
    )
    assert response.status_code == 200
    assert response.json()["managed"] is True
    assert response.json()["paused"] is True

    response = client.post(
        "/api/v1/subscriptions",
        headers=auth,
        json={"feed_url": "https://example.com/ordinary", "group_id": column_group.id},
    )
    _assert_conflict(response, "managed_group", "不能将普通订阅放入系统托管分组。")

    response = client.post(
        "/api/v1/subscriptions", headers=auth, json={"feed_url": "https://example.com/ordinary"}
    )
    assert response.status_code == 201
    ordinary = response.json()
    response = client.patch(
        f"/api/v1/subscriptions/{ordinary['id']}",
        headers=auth,
        json={"group_id": column_group.id},
    )
    _assert_conflict(response, "managed_group", "不能将普通订阅放入系统托管分组。")

    response = client.post(
        "/api/v1/groups", headers=auth, json={"name": "子分组", "parent_id": column_group.id}
    )
    _assert_conflict(response, "managed_group", "系统托管分组不支持新建子分组。")

    for payload in ({"name": "重命名"}, {"parent_id": user_group["id"]}):
        response = client.patch(group_path, headers=auth, json=payload)
        _assert_conflict(response, "managed_group", "系统托管分组不支持修改或删除。")

    response = client.delete(group_path, headers=auth)
    _assert_conflict(response, "managed_group", "系统托管分组不支持修改或删除。")


def test_user_groups_remain_mutable(client, auth):
    response = client.post("/api/v1/groups", headers=auth, json={"name": GROUP_NAME})
    assert response.status_code == 201
    parent = response.json()
    assert parent["managed"] is False

    response = client.post(
        "/api/v1/groups", headers=auth, json={"name": "子", "parent_id": parent["id"]}
    )
    assert response.status_code == 201
    child = response.json()
    assert child["managed"] is False

    response = client.post(
        "/api/v1/subscriptions", headers=auth, json={"feed_url": "https://example.com/user"}
    )
    assert response.status_code == 201
    ordinary = response.json()
    assert ordinary["managed"] is False

    parent_path = f"/api/v1/groups/{parent['id']}"
    child_path = f"/api/v1/groups/{child['id']}"
    subscription_path = f"/api/v1/subscriptions/{ordinary['id']}"
    response = client.patch(parent_path, headers=auth, json={"name": "新父"})
    assert response.status_code == 200
    assert response.json()["name"] == "新父"
    assert response.json()["managed"] is False

    response = client.patch(subscription_path, headers=auth, json={"group_id": child["id"]})
    assert response.status_code == 200
    assert response.json()["group_id"] == child["id"]
    assert response.json()["managed"] is False
    response = client.get("/api/v1/groups", headers=auth)
    assert response.status_code == 200
    assert {group["id"]: group["managed"] for group in response.json()["items"]} == {
        parent["id"]: False,
        child["id"]: False,
    }
    response = client.get("/api/v1/subscriptions", headers=auth)
    assert response.status_code == 200
    assert response.json()["items"][0]["managed"] is False
    _assert_conflict(client.delete(child_path, headers=auth), "group_not_empty", "只能删除空分组")
    _assert_conflict(client.delete(parent_path, headers=auth), "group_not_empty", "只能删除空分组")

    response = client.patch(subscription_path, headers=auth, json={"group_id": None})
    assert response.status_code == 200
    assert response.json()["group_id"] is None
    assert client.delete(child_path, headers=auth).status_code == 204
    assert client.delete(parent_path, headers=auth).status_code == 204
