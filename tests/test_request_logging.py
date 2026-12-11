import json
import unittest

from request_logging import LibraryFlask, configure_request_logging


class TestRequestLogging(unittest.TestCase):
    def test_secrets_are_excluded_from_logs(self):
        app = LibraryFlask(__name__)
        configure_request_logging(app)
        marker = "PRIVATE_TEST_MARKER"

        @app.post("/items/<item>")
        def create_item(item):
            return "", 201

        @app.get("/broken")
        def broken():
            raise ValueError(marker)

        client = app.test_client()
        client.set_cookie("session_token", marker)

        with self.assertLogs("library.requests", level="INFO") as logs:
            client.post(
                f"/items/{marker}?token={marker}",
                data={"password": marker},
                headers={"Authorization": f"Bearer {marker}"},
            )
            client.get(f"/missing/{marker}")
            client.get("/broken")

        messages = [entry.getMessage() for entry in logs.records]
        self.assertNotIn(marker, "\n".join(messages))

        records = [json.loads(message) for message in messages]
        self.assertEqual([r["status_code"] for r in records], [201, 404, 500])
        self.assertEqual([r["level"] for r in records], ["INFO", "WARNING", "ERROR"])
        self.assertEqual([r["route"] for r in records], ["/items/<item>", "unmatched", "/broken"])
        self.assertEqual(records[-1]["error_type"], "ValueError")
