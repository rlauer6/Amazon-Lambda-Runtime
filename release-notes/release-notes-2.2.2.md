# Release Notes — Amazon-Lambda-Runtime v2.2.3

**Released:** 2026-10-01  
**Maintainer:** Rob Lauer \<rclauer@gmail.com\>

---

## Overview

Version 2.2.3 is a build-system modernisation and correctness release. It
reverts or adjusts several infrastructure additions introduced in 2.2.2,
tightens the `run()` event-loop response check, cleans up exported
symbols, and updates documentation throughout. No new public API methods
are added.

---

## Bug Fixes

### `Amazon::Lambda::Runtime`

- **`run()` — response-check regression fixed.** The condition
  `elsif (defined $response)` introduced in 2.2.2 has been reverted to
  `elsif ($response)`. A defined-but-false response (e.g. `0` or `""`)
  will no longer attempt to send an invocation response; handlers that
  need to send such values should call `send_invocation_response()`
  directly.
- **`$EVENT_ALB` removed from `@EXPORT_OK`.** The ALB event-source
  constant is no longer exported from `Amazon::Lambda::Runtime` itself;
  it remains available from `Amazon::Lambda::Runtime::Event`. Callers
  should import event-source constants exclusively from
  `Amazon::Lambda::Runtime::Event qw(:all)`.

### `Amazon::Lambda::Runtime::Event`

- `@EXPORT_OK` reordered: `$EVENT_SQS`, `$EVENT_SNS`, `$EVENT_S3`,
  `$EVENT_EVENTBRIDGE`, `$EVENT_ALB` (consistent, SQS-first ordering).

---

## Documentation Updates

### `Amazon::Lambda::Runtime` (POD / `README.md`)

- **Execution lifecycle** section rewritten to more accurately describe
  the `bootstrap` → `plambda.pl` invocation chain without over-specifying
  internal implementation details.
- **Event framework** description updated: the supported event-source
  count is now described as "the four most common" (SQS, SNS, S3,
  EventBridge), removing the erroneous inclusion of ALB in the prose
  count.
- **SEE ALSO** section trimmed: per-event-class links
  (`Event::ALB`, `Event::EventBridge`, `Event::S3`, `Event::SNS`,
  `Event::SQS`) removed; readers are directed to
  `Amazon::Lambda::Runtime::Event` instead.
- Removed the paragraph stating that `Amazon::Lambda::Runtime` is "the
  runtime foundation used by `Amazon::Lambda::Runtime::Builder`".

### `Amazon::Lambda::Runtime::Context` (POD)

- **Context attribute getter** section revised: the list now uses
  snake_case method names (`functionName`, `functionVersion`,
  `logGroupName`, `logStreamName`, `memoryLimitInMb`, `deadlineMs`)
  with a note that the snake_case accessors also work, replacing the
  previous dual camelCase / snake_case table.
- Synopsis corrected: `{ headers => }` → `{ headers => {...} }` (the
  previous release had introduced a syntax error in the example).

### `Amazon::Lambda::Runtime::Event` (POD)

- `get_headers` documentation removed (the method lives on
  `Event::Base`, not `Event`).
- **Supported Event Sources** demoted from a top-level `=head1` to a
  `=head2` subsection.
- `aws:alb` entry removed from the supported-sources list in POD.

### `bin/plambda.pl`

- **Synopsis** changed from `LAMBDA_MODULE=My::Lambda plambda.pl` back
  to `plambda.pl $module` (positional-argument form).
- **Description** simplified to "Stub driver that invokes your AWS
  Lambda method. Part of the Perl Lambda Runtime system." — removing
  the detailed internal description of `LAMBDA_MODULE` / `_HANDLER`
  mechanics.

---

## Dependency Changes

### Added

| Package | Version | File |
|---|---|---|
| `Log::Log4perl::Level` | `0` | `requires`, `cpanfile` |

### Test dependencies

| Package | Change |
|---|---|
| `Test::More` | Added to `test-requires` |

### `cpanfile` (full list)

```
requires "Class::Accessor::Fast", "0.51";
requires "Date::Format",          "2.24";
requires "HTTP::Tiny",            "0.088";
requires "JSON",                  "4.10";
requires "JSON::PP",              "4.16";
requires "Log::Log4perl",         "1.57";
requires "Log::Log4perl::Level",  "0";
requires "Readonly",              "2.05";
requires "Test::More",            "";
requires "URI::Escape",           "5.34";
```

> **Note:** `Test::More` appears in `cpanfile` as a `requires` entry
> in this release. It is listed in `test-requires` and is a core
> module; a future release will move it to the correct `test_requires`
> section of the cpanfile.

---

## Build System Changes

The `Makefile` and managed `.includes/` fragments have been updated to
align with the current `CPAN::Maker::Bootstrapper` conventions. The
headline changes relative to 2.2.2 are:

### Removed managed files

| File | Reason |
|---|---|
| `.includes/bootstrap.mk` | Removed — self-hosting bootstrap support extracted |
| `.includes/publish.mk` | Removed — PAUSE publishing support extracted |

### `.includes/local.mk`

- `local/.installed` sentinel file removed; the `local` target now
  depends directly on `cpanfile`.
- When `CPAN_INSTALLER` is unset the recipe now exits cleanly after
  creating `local/lib/perl5` rather than falling through to the
  installer `case` block.
- Separate `test-requires.cpanfile` install step removed; a single
  `cpm install -L local` invocation now installs all dependencies from
  the unified `cpanfile`.

### `.includes/perl.mk`

- Verbose progress echoes removed from syntax-check and lint macros
  (`echo -n "Checking SYNTAX..."`, `echo "OK"`, etc.). Tidiness and
  critic checks now emit a single `>&2` line (`Checking tidiness...`,
  `Critiquing...`).
- `LOCAL_PREREQ` now tracks the `local` target (not `local/.installed`).
- `perlcritic` output redirected from `>/dev/null 2>&1` to `2>&1` so
  critic findings appear in the terminal.

### `.includes/update.mk`

- `MANAGED_MK_FILES` / `MANAGED_FILES` split collapsed back into a
  single `MANAGED_FILES` list.
- `MANIFEST` target removed.
- `post-update` loop variable updated to iterate over `MANAGED_FILES`.
- `update.mk` and `upgrade.mk` removed from the managed-files list
  (they are updated unconditionally inside the `update` recipe).

### `Makefile`

- `PACKAGE_VERSION` export and `cpanfile.runtime` target removed.
- `DARKPAN_REQUIRES` / `DARKPAN_URL` support removed.
- `find-files` macro no longer accepts a fourth glob pattern argument;
  `TESTS` now matches only `*.t` (previously also `*.p[ml]`).
- `cpanfile.requires`, `cpanfile.suggests`, and `cpanfile.recommends`
  declared `.INTERMEDIATE`.
- `requires.raw`, `recommends.raw`, `suggests.raw`, and
  `test-requires.raw` declared `.INTERMEDIATE`.
- `test-requires` scan simplified: the two-step
  `test-requires.scan` → `test-requires.raw` pipeline and the
  `provides`-filtering pass are removed; `test-requires.raw` is now
  produced directly by `scandeps-static`.
- Pattern rule `%: %.raw` simplified: `cmb filter` replaces the
  previous two-step `cmb filter` → `cmb deps-filter` pipeline.
- `provides` target removed from `GENERATED_FILES`; it remains in
  `CLEANFILES`.
- `extra-files` / `extra-files.mk` targets merged: `extra-files.mk`
  now depends directly on `buildspec.yml` and generates itself without
  a separate `extra-files` intermediate; `git ls-files` verification
  removed.
- `extra-files.mk` included with `-include` (silent) rather than a
  conditional `ifeq`.
- `-include .includes/bootstrap.mk` and `include .includes/publish.mk`
  directives removed.
- `TARBALL_ORDER_ONLY_PREREQS` variable removed.
- `PERL5LIB` prefix removed from the `cpan-maker` invocation in the
  tarball recipe.
- `$(MODULE_PATH).in` recipe: `gen-vars-file` call moved after the
  `tmpl` variable is resolved.
- `test-local` phony target removed; `test` depends only on
  `$(GSOURCE_FILES)`.
- `cmb_md5sums.txt` added to `CLEANFILES`.

### `.gitignore`

The following patterns were **removed** (they are now managed by the
project's own ignore rules rather than the bootstrapper template):

```
**/*.bak
**/*.log
**/*.pod
**/*.tmp
**/.\#*
**/\#*
cpanfile.*
test-requires.cpanfile
test-requires.scan
!cpanfile.darkpan
```

### `project.mk`

- `install` target (`cpanm -n -v -l $(HOME) <tarball>`) removed.

---

## Upgrade Notes

1. **No API changes** that affect runtime behaviour for most callers.
2. If you import `$EVENT_ALB` from `Amazon::Lambda::Runtime`, update
   your import to use `Amazon::Lambda::Runtime::Event` instead:
   ```perl
   use Amazon::Lambda::Runtime::Event qw($EVENT_ALB);
   # or
   use Amazon::Lambda::Runtime::Event qw(:all);
   ```
3. Run `make update` to pull the refreshed `.includes/` files from the
   installed `CPAN::Maker::Bootstrapper`.
4. The `local/.installed` sentinel file is no longer created; remove it
   from any custom scripts or CI cache keys that reference it.
5. `DARKPAN_REQUIRES` / `DARKPAN_URL` support has been removed from the
   `Makefile`. Projects using Darkpan integration should manage that
   separately via `config.mk` overrides.