from __future__ import annotations

import re
import sys
from datetime import (
    date,
    datetime,
    time
)
from decimal import Decimal
from enum import Enum
from typing import (
    Any,
    ClassVar,
    Literal,
    Optional,
    Union
)

from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    RootModel,
    SerializationInfo,
    SerializerFunctionWrapHandler,
    field_validator,
    model_serializer
)


metamodel_version = "1.12.0"
version = "None"


class ConfiguredBaseModel(BaseModel):
    model_config = ConfigDict(
        serialize_by_alias = True,
        validate_by_name = True,
        validate_assignment = True,
        validate_default = True,
        extra = "forbid",
        arbitrary_types_allowed = True,
        use_enum_values = True,
        strict = False,
    )





class LinkMLMeta(RootModel):
    root: dict[str, Any] = {}
    model_config = ConfigDict(frozen=True)

    def __getattr__(self, key:str):
        return getattr(self.root, key)

    def __getitem__(self, key:str):
        return self.root[key]

    def __setitem__(self, key:str, value):
        self.root[key] = value

    def __contains__(self, key:str) -> bool:
        return key in self.root


linkml_meta = LinkMLMeta({'default_prefix': 'pub',
     'default_range': 'string',
     'description': 'LinkML rendering of the benchmark publication model.',
     'id': 'https://example.org/lutaml/bench/publication',
     'imports': ['linkml:types'],
     'name': 'publication_catalog',
     'prefixes': {'linkml': {'prefix_prefix': 'linkml',
                             'prefix_reference': 'https://w3id.org/linkml/'},
                  'pub': {'prefix_prefix': 'pub',
                          'prefix_reference': 'https://example.org/lutaml/bench/publication'},
                  'xsd': {'prefix_prefix': 'xsd',
                          'prefix_reference': 'http://www.w3.org/2001/XMLSchema#'}},
     'source_file': '/Users/mulgogi/src/wt/lens-2103-bench/benchmark/competitive/fixtures/linkml/publication.linkml.yaml'} )

class Status(str, Enum):
    draft = "draft"
    review = "review"
    final = "final"



class Publication(ConfiguredBaseModel):
    """
    A published research output.
    """
    linkml_meta: ClassVar[LinkMLMeta] = LinkMLMeta({'from_schema': 'https://example.org/lutaml/bench/publication'})

    id: str = Field(default=..., json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })
    title: str = Field(default=..., json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })
    status: Optional[Status] = Field(default=None, json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })
    issued: Optional[date] = Field(default=None, json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })
    price: Optional[float] = Field(default=None, json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })
    peer_reviewed: Optional[bool] = Field(default=None, json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })
    authors: list[Author] = Field(default=..., min_length=1, json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })
    identifiers: Optional[list[Identifier]] = Field(default=None, json_schema_extra = { "linkml_meta": {'domain_of': ['Publication']} })


class Author(ConfiguredBaseModel):
    linkml_meta: ClassVar[LinkMLMeta] = LinkMLMeta({'from_schema': 'https://example.org/lutaml/bench/publication'})

    name: str = Field(default=..., json_schema_extra = { "linkml_meta": {'domain_of': ['Author']} })
    orcid: Optional[str] = Field(default=None, json_schema_extra = { "linkml_meta": {'domain_of': ['Author']} })


class Identifier(ConfiguredBaseModel):
    linkml_meta: ClassVar[LinkMLMeta] = LinkMLMeta({'from_schema': 'https://example.org/lutaml/bench/publication'})

    scheme: Optional[str] = Field(default=None, json_schema_extra = { "linkml_meta": {'domain_of': ['Identifier']} })
    value: str = Field(default=..., json_schema_extra = { "linkml_meta": {'domain_of': ['Identifier']} })


# Model rebuild
# see https://pydantic-docs.helpmanual.io/usage/models/#rebuilding-a-model
Publication.model_rebuild()
Author.model_rebuild()
Identifier.model_rebuild()
