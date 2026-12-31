---
layout: ../layouts/Docs.astro
title: Events and Stability
---

# Events, concurrency, and development

This page carries the Store lifecycle and operational contract: event hooks, error handling, thread safety, and development notes.

## Event system

```ruby
store.on(:model_save) { |data| logger.info("Saved #{data[:model].class}") }
store.on(:model_fetch) { |data| logger.debug("Fetched #{data[:key]}") }
store.on(:model_destroy) { |data| audit_log << data }
```

Events: `:model_save`, `:model_fetch`, `:model_update`, `:model_destroy`, `:model_save_all`, `:model_import`, `:model_export`, `:model_load_error`, `:composite_model_stored`, `:polymorphic_model_resolved`.

## Error handling

`Lutaml::Store::Error` is the error root:

- `ConfigurationError` — invalid store or adapter config
- `BackendError` — adapter-level failures
- `ModelNotRegisteredError` — operations on unregistered models
- `InvalidKeyError` — missing or invalid key fields
- `PolymorphicUpdateError` — polymorphic type conflicts
- `CompositeModelError` — composite model handling failures

`NotFoundError` (Source layer) is the definitive-miss signal; `BackendError` covers transport/backend failures.

## Thread safety

- `Adapter::Memory`: writes are synchronized with a Monitor; reads use a frozen snapshot.
- `Adapter::FileSystem`: safe across threads and processes that share one directory. `transaction { ... }` holds the exclusive lock for the whole block.
- `Adapter::Sqlite`: SQLite locking with a busy timeout; `update` uses `BEGIN IMMEDIATE`.
- `CacheStore`: all operations run under one lock per instance. The TTL and LRU bookkeeping is per process.
- `BasicStore`: the optional read cache is per process. Disable it (`cache: { enabled: false }`) when other processes write the same store.

A `get` followed by a `set` is never atomic. Use `update` for a read-modify-write.

## Development

```sh
bin/setup             # Install dependencies
bundle exec rake      # Run specs + rubocop
bundle exec rspec     # Run all specs
bundle exec rspec spec/lutaml/store/database_store_spec.rb  # Single spec file
bundle exec rubocop   # Lint
```

The `lutaml` gem requires Ruby >= 3.0.0; Store ships inside the gem.

## Contributing and license

Bug reports and pull requests are welcome on GitHub at [lutaml/lutaml](https://github.com/lutaml/lutaml).

BSD-2-Clause. See the repository `LICENSE.md` for details.

Copyright Ribose.
