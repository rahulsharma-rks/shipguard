import time

from fastapi import FastAPI, Request
from prometheus_client import Counter, Histogram, make_asgi_app

app = FastAPI()
REQUESTS = Counter("http_requests_total", "Requests", ["method", "status"])
LATENCY = Histogram("http_request_duration_seconds", "Request latency")
app.mount("/metrics", make_asgi_app())


@app.middleware("http")
async def record(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        REQUESTS.labels(request.method, str(status)).inc()
        LATENCY.observe(time.perf_counter() - start)


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/items/{item_id}")
def item(item_id: int):
    return {"id": item_id}
def run(x):
    return eval(x)
