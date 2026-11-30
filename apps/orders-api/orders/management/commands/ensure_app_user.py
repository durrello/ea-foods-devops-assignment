import os
import re

from django.core.management.base import BaseCommand, CommandError
from django.db import connection

NAME = re.compile(r"^[A-Za-z0-9_]{1,32}$")
PRIVILEGES = "SELECT, INSERT, UPDATE, DELETE"


class Command(BaseCommand):
    help = "Create the least-privilege application database user if it does not exist. Run as the admin user."

    def handle(self, *args, **options):
        user = os.environ.get("APP_DB_USER", "")
        password = os.environ.get("APP_DB_PASSWORD", "")
        database = connection.settings_dict["NAME"]
        if not NAME.match(user) or not NAME.match(database):
            raise CommandError("APP_DB_USER and DB_NAME must be 1-32 letters, digits or underscores")
        if not password:
            raise CommandError("APP_DB_PASSWORD is not set")

        with connection.cursor() as cur:
            cur.execute("SELECT COUNT(*) FROM mysql.user WHERE user = %s AND host = '%%'", [user])
            exists = cur.fetchone()[0] > 0
            if exists:
                self.stdout.write(f"user {user} exists, password left to rotation")
            else:
                cur.execute(f"CREATE USER `{user}`@'%%' IDENTIFIED BY %s REQUIRE SSL", [password])
                self.stdout.write(f"created user {user}")
            cur.execute(f"GRANT {PRIVILEGES} ON `{database}`.* TO `{user}`@'%%'", [])
        self.stdout.write(f"granted {PRIVILEGES} on {database}.* to {user}")
