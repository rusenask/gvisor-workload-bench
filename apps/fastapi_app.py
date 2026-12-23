from fastapi import FastAPI
from pydantic import BaseModel

app = FastAPI()


class ItemResponse(BaseModel):
    item_id: int
    name: str
    tags: list[str]
    score: float


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/items/{item_id}", response_model=ItemResponse)
def read_item(item_id: int):
    return ItemResponse(
        item_id=item_id,
        name=f"item-{item_id}",
        tags=["bench", "json", "fastapi"],
        score=float(item_id) * 1.5,
    )
