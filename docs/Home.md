---
title: Zite documentation
tags:
  - zite
  - moc
---

# Zite documentation

Zite is an embedded database engine written in Zig. This note is the map of the
documentation. The repository root is the vault; notes live in `docs/`.

## Start here

- [[Overview]]: what Zite is, what exists today and what is planned.
- [[Usage]]: build options, the storage API with an example, configuration.
- [[Build]]: toolchain, build, test, fuzz, benchmark and CI commands.

## Design

- [[architecture|Architecture]]: the target design: layers, concurrency model, module
  system, storage layer choice.
- [[Modules]]: the source modules that exist today, their entry points and how they
  depend on each other.

## Storage

- [[docs/storage|Storage layer]]: the key-value interface, the LMDB Engine and the ZID
  Engine, how to pick one, tests and limitations.
- [[storage-rel|storage-rel trees]]: the ordered stores behind tables and indexes: key
  layout, contract, limits and tests.
- [[storage-format|Storage format, file layer, pager and WAL]]: on-disk layout, page
  cache, write-ahead log, recovery, durability levels.

## Project infrastructure

- [[ci|Continuous integration]]: how the workflows are generated from CUE and how to
  change them.

## Plain Markdown files

These stay ordinary GitHub Markdown and are linked with Markdown links.

| File | Contents |
| --- | --- |
| [README.md](../README.md) | Project summary and quick start |
| [CONTRIBUTING.md](../CONTRIBUTING.md) | Branch, pull request, testing and documentation rules |
| [AGENTS.md](../AGENTS.md) | Rules for automated contributors, including the documentation rule |
| [plan.md](plan.md) | Milestones, open design questions, decisions, risks |
| [toolchain.md](toolchain.md) | Every pinned tool and dependency, and why |
| [bench/results/README.md](../bench/results/README.md) | Storage benchmark notes: LMDB Engine against ZID Engine |
| [bench/results/storage.md](../bench/results/storage.md) | Latest generated benchmark table |
