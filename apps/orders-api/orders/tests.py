from django.test import TestCase

from .models import Order


class HealthTests(TestCase):
    def test_health_is_ok(self):
        res = self.client.get("/health")
        self.assertEqual(res.status_code, 200)
        self.assertEqual(res.json(), {"status": "ok"})

    def test_health_ignores_unknown_host(self):
        res = self.client.get("/health", headers={"host": "10.0.3.17"})
        self.assertEqual(res.status_code, 200)

    def test_health_does_not_query_the_database(self):
        with self.assertNumQueries(0):
            self.client.get("/health")


class OrdersTests(TestCase):
    def test_empty_list(self):
        res = self.client.get("/orders")
        self.assertEqual(res.status_code, 200)
        self.assertEqual(res.json(), {"count": 0, "orders": []})

    def test_returns_orders_newest_first(self):
        Order.objects.create(item="rice 50kg", quantity=3)
        Order.objects.create(item="cooking oil 5l", quantity=8)
        body = self.client.get("/orders").json()
        self.assertEqual(body["count"], 2)
        self.assertEqual([o["item"] for o in body["orders"]], ["cooking oil 5l", "rice 50kg"])
        self.assertEqual(set(body["orders"][0]), {"id", "item", "quantity", "created_at"})

    def test_caps_the_response_at_100_rows(self):
        Order.objects.bulk_create([Order(item=f"item {i}", quantity=1) for i in range(120)])
        self.assertEqual(self.client.get("/orders").json()["count"], 100)

    def test_post_is_rejected(self):
        self.assertEqual(self.client.post("/orders").status_code, 405)
