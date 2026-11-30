from django.http import JsonResponse
from django.views.decorators.http import require_GET

from .models import Order

MAX_ROWS = 100


@require_GET
def orders(request):
    rows = list(Order.objects.values("id", "item", "quantity", "created_at")[:MAX_ROWS])
    return JsonResponse({"count": len(rows), "orders": rows})
