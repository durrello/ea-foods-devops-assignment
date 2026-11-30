from django.core.management.base import BaseCommand

from orders.models import Order

SAMPLE = [("maize flour 25kg", 12), ("cooking oil 5l", 8), ("rice 50kg", 3)]


class Command(BaseCommand):
    help = "Insert sample orders if the table is empty. Safe to run twice. Local demo use only."

    def handle(self, *args, **options):
        if Order.objects.exists():
            self.stdout.write("orders already present, nothing to do")
            return
        Order.objects.bulk_create([Order(item=item, quantity=qty) for item, qty in SAMPLE])
        self.stdout.write(f"created {len(SAMPLE)} sample orders")
