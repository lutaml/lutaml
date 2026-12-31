from __future__ import annotations

from datetime import date, datetime
from enum import Enum
from typing import Annotated, Literal, Optional

from pydantic import BaseModel, ConfigDict, Field, field_validator

Age = Annotated[int, Field(ge=0, le=150, description="Age in years")]


class Status(str, Enum):
    """Lifecycle status."""

    active = "active"
    in_progress = "in-progress"
    retired = "retired"


class Address(BaseModel):
    """Postal address."""

    street: str
    city: str = Field(default="Unknown", description="City name")
    postal_code: Optional[str] = Field(default=None, pattern=r"^[0-9]{5}$")


class Person(BaseModel):
    """A person record."""

    model_config = ConfigDict(populate_by_name=True)

    id: str = Field(..., description="Primary identifier")
    name: str = Field(..., alias="full_name", description="Display name")
    age: Age
    status: Status
    tags: list[str] = Field(default_factory=list)
    aliases: set[str] = Field(default_factory=set)
    best_friend: Optional[Person] = None
    address: Address
    score: float = Field(
        default=0.0,
        ge=0.0,
        le=100.0,
    )
    joined: date
    updated_at: Optional[datetime] = None
    kind: Literal["person", "organization"] = "person"

    @field_validator("name")
    @classmethod
    def check_name(cls, value: str) -> str:
        if not value.strip():
            raise ValueError("name must not be blank")
        return value
