"""Retailer plug-in interface.

To add a retailer:
  1. Create dealmon/retailers/<name>.py with a Retailer subclass decorated @register("<name>").
  2. Import it in dealmon/retailers/__init__.py.
  3. Add a `retailers: <name>:` block to the YAML. Everything under it is passed to
     __init__ as `options`.
fetch() must return only listings the adapter has confirmed belong to the configured
store (store_verified=True); anything it can't confirm should raise StoreNotVerified.
"""

from __future__ import annotations

from abc import ABC, abstractmethod
from typing import ClassVar

from ..http import PoliteSession
from ..models import Listing

_REGISTRY: dict[str, type["Retailer"]] = {}


class StoreNotVerified(Exception):
    """The page wasn't scoped to the configured store; results are discarded."""


class ParseError(Exception):
    """The page layout changed; the adapter couldn't find what it expected."""


class Retailer(ABC):
    key: ClassVar[str]
    display_name: ClassVar[str]

    def __init__(self, options: dict, http: PoliteSession):
        self.options = options
        self.http = http

    @abstractmethod
    def fetch(self) -> list[Listing]:
        """Return every listing found by this retailer's configured searches."""

    def describe(self) -> str:
        return self.display_name


def register(key: str):
    def deco(cls: type[Retailer]) -> type[Retailer]:
        cls.key = key
        _REGISTRY[key] = cls
        return cls
    return deco


def build(key: str, options: dict, http: PoliteSession) -> Retailer:
    if key not in _REGISTRY:
        raise KeyError(f"unknown retailer {key!r}; available: {', '.join(sorted(_REGISTRY))}")
    return _REGISTRY[key](options, http)
