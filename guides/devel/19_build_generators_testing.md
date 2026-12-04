# 19 Build, generators, and testing

> **Status: draft.** Written through once; not yet re-verified against a live
> build. See [README](README.md) for conventions.

The operational knowledge for working on the tree day to day: how it builds, what
is generated and by which generator, the development build discipline, and the
test suites. This chapter is the one place that is legitimately about *workflow*
rather than internals — but it is developer workflow, not user usage.

## The build flow

In-place build:

```sh
cd ext && ruby extconf.rb && make
```

or from the repo root:

```sh
rake build_ext     # cd ext && ruby extconf.rb && make
rake clean_ext     # cd ext && make distclean
rake test          # every suite below, plus stub_check; also the default task
rake spec          # :build_ext + spec/*_spec.rb
rake spec_ai       # :build_ext + spec_ai/
rake spec_unit     # :build_ext + spec/UnitTest/
```

`extconf.rb` requires `ruby/memory_view.h` (Ruby 3.0+), which the
[MemoryView](18_memory_view_protocol.md) support depends on.

### Why rake-compiler is not used

`rake compile` (`Rake::ExtensionTask`) was tried and abandoned: the generator
preprocessing (`carray_cast_func.rb`, `carray_stat_proc.rb`, `carray_math.rb` /
`mkmath.rb`) reads `carray_config.h` from the cwd and writes generated `.c` into
the cwd, while rake-compiler runs extconf in `tmp/<plat>/…`, so generated files
never reach `ext/` and the build comes up short (missing `conj`, etc.). The
in-place `rake build_ext` matches the generators' cwd assumptions exactly.

### The header-touch / merge rebuild rule

**After editing any `ext/*.h` (or merging a branch), do a full distclean rebuild:**

```sh
rake clean_ext && rake build_ext
```

Incremental `make` has been observed repeatedly to keep a stale binary after a
header change — the exact mechanism is unconfirmed, but `make distclean` (which
deletes the Makefile and all `.o`s) is the only reliable fix; `rm -f *.o` is not
enough. Always confirm a fix actually took with a quick probe (one bench or one
behaviour check), not just the build's exit code (memory:
stale-build-after-git-ops). And when running ad-hoc `ruby -Iext -Ilib -e …` in a
worktree, assert the loaded bundle path — a momentarily-missing local bundle makes
`require "carray"` silently fall back to the installed gem's stale bundle, which
manifests as phantom bugs (memory: worktree-gem-shadow).

## The generators

Several `.c` files are **generated — never hand-edit them**; edit the generator:

| Generator | Emits | Covered in |
|-----------|-------|------------|
| `ext/mkkernel.rb` | `carray_kernels.c` — typed kernel coverage | [ch. 12](12_mkkernel_dsl.md) |
| `ext/mk_call_cfunc.rb` | `carray_call_cfunc.c` — vectorised scalar-func dispatch | [ch. 14](14_call_cfunc.md) |
| `ext/mkmath.rb` + `carray_math.rb` | math-function kernels | — |
| `ext/carray_cast_func.rb` | cast functions | — |
| `ext/carray_stat_proc.rb` | (retired in E.7; stub remains for diff minimisation) | — |

Generator comments are emitted into the output, so even a comment fix goes in the
generator. Adding a new `ext/*.c` requires re-running `extconf.rb` (existing build
trees only; a fresh checkout is fine). A 3.x simplification of the math generator
is planned.

## The development build discipline: `CARRAY_DEV=1`

**Every dev machine must export `CARRAY_DEV=1` permanently.** The smoke surface is
excluded from the release binary, so without
the env var, ~41 spec_ai files (~639 tests) silently `omit` and regression-detection
drops:

```sh
echo 'export CARRAY_DEV=1' >> ~/.zshrc      # or .bashrc, or direnv
echo $CARRAY_DEV                            # must print 1
```

Run a release build (smoke excluded) deliberately with `CARRAY_DEV= rake build_ext`
or `unset CARRAY_DEV`. `rake install` (gem build) always runs a release build, so
smoke never reaches gem users. Daily dev runs smoke-in.

### Telling a dev build from a release build

The tests that need the smoke surface guard themselves on it:

```ruby
omit "requires CARRAY_DEV_BUILD" unless CAGrid.method_defined?(:_describe_axes)
```

So a release build does not fail them — it omits them, and the omission count
is the signal. A dev run reports omissions in the dozens. Hundreds means the
extension was built without `CARRAY_DEV`, whatever the environment says now:

```sh
echo $CARRAY_DEV                            # must print 1
rake clean_ext && rake build_ext            # then rebuild with it exported
```

## The test suites

There are three, in two frameworks, and `rake test` runs all of them.

- **`spec_ai/`** — the `test/unit` suite, and the one 3.0 grew. Rich on
  MemoryView and CAStride (`test_memory_view*.rb`, `test_ca_obj_stride*.rb`,
  `test_castride_family.rb`, `ext_memory_view_test/` for the C-side MV borrower
  peer). `rake spec_ai`.
- **`spec/*_spec.rb`** — the RSpec suite carried over from 2.x; `rake spec`, or
  `ruby spec/spec_all.rb`. Not exhaustive, but it is the only thing pinning
  parts of the 2.x surface: the type
  predicates, the `elem_*` family, `inherit_mask`, `bind` / `bind_with`.
  spec_ai does not call any of those.
- **`spec/UnitTest/`** — one `test/unit` file, also from 2.x, applying the same
  mixin to nine view classes. `rake spec_unit`.

`rake spec_ai` does more checks, these about the code between `ca_attach` and
`ca_detach` ([ch. 4](04_attach_lifecycle.md)). A raise between them skips the
detach, and the test that caused it still passes, so nothing else would report
it:

- **`attach_note_check`** runs first. It finds every `ca_attach`,
  `ca_allocate`, `ca_attach_n` and `ca_allocate_n` in `ext/*.c` and in the
  templates of `ext/mkkernel.rb`, and wants each one to say why it cannot be
  left attached, in a comment of the form
  `/* attach: nothing raises before the detach */` on the same line or the
  line above. Code that runs Ruby while
  an array is attached does not get a note; it goes through `ca_attach_window`
  or `ca_iter_ensure`, which detach the arrays however the code is left. The
  attach machinery itself (`carray_core.c`, the kernel-iterator and sweep
  engines, the views' operation-table slots) is exempt.
  `rake attach_note_check` runs it alone. Given paths, it checks those instead, so a
  C extension built on carray can run it over its own sources from a carray
  checkout: `ruby path/to/carray/utils/check_attach_notes.rb ext/`.
- **`cleanup_form_check`** finds an array that is synced with `ca_sync` and
  then detached with `ca_detach`: when the sync raises, the detach is skipped.
  Such an array is detached with `ca_sync_detach`, which detaches even when
  the sync raises. It also finds a buffer that is taken with `ALLOC_N` or
  `xmalloc` and given back with `xfree` in the same function. A raise
  between the two leaks the buffer, so memory that lives only inside the call is taken with
  `ALLOCV_N` and given back with `ALLOCV_END`. A buffer that is kept after
  the call and freed in the function only on one path carries a note of the
  form `/* buffer: kept by the view; freed here only when the export fails */`.
  Like `attach_note_check`, it checks the paths it is given:
  `ruby path/to/carray/utils/check_cleanup_forms.rb ext/`.
- **`spec/spec_ai/attach_balance.rb`** is loaded ahead of the tests. In a
  development build, CArray counts the views that are attached, and this
  checks that the count is the same after each test as before it. To get
  the check on a single file run by hand, load it with
  `-r ./spec/spec_ai/attach_balance.rb`.
- **`CArray.__iter_buffers__`** (development build) counts the buffers the
  kernel iterator took for a walk and has not given back.
  `spec/spec_ai/test_iter_delivery_detectors.rb` compares it, with the
  attached views, around every walk of the delivery matrix, and also checks
  that a read walk creates nothing, that values a walk gathers survive a
  collection, and that a partial view never asks a lazily backed root for
  all of it.

### Fast paths and `rake spec_ai_general`

A fast path answers what a general path also answers, by a different
algorithm: the CAStack tile cache, the loop-interchange reduction, the
streaming reduction of a lazy expression, the per-parent decomposition of a
meld's reductions. Each one has a name and tests `ca_fast_path(CA_SC_name)`
(declared in `ext/carray_internal.h`, the names listed in
`ca_shortcut_names` in `ext/carray_core.c`) alongside its own condition; a
Ruby one tests `CArray.__fast_paths_enabled__(:name)`. In a development build
a process started with `CARRAY_GENERAL_PATH=1` has all of them off, so the
general paths run everywhere, and one started with
`CARRAY_SHORTCUTS_OFF=name1,name2` has only the named ones off (a name that
is not in the list is warned about). This is how a single fast path is
measured or checked against its general path. In a release build the C test
is the constant 1 and neither variable has an effect.

`rake spec_ai_general` runs spec_ai that way. The two runs together compare
every fast path with its general path on the whole suite. A test that fails
in only one of them points at a fault in one of the two paths.

The categorical, segment and group iterators are fast paths of this kind too. Their C kernels (the reduceat, fiber-scatter and scan kernels, and the group engine) are a faster way to what the core answers for each group, and with the fast paths off every group is reduced by the core itself. Only folding a band into a group statistic (`axis: [:group, k]`) has no route but the engine. `spec/spec_ai/test_iterator_kernels_follow_switch.rb` runs one battery both ways in two child processes, checks that no kernel runs with the fast paths off, and compares the answers. It spies the per-group kernels that `utils/dunder_methods.txt` lists, so a kernel added there is covered.

`CARRAY_GENERAL_PATH=2` goes one step further for the kernel iterator. It
switches the fast paths off as `1` does, and the iterator then delivers
every source by transfer: the whole view gathered into scratch through the
view's own `ca_xfer_all`, and on a write the changed cells sent back through
it. That walk keeps none of the iterator's promises itself — the view's
transfer keeps them — so it is the reference for the iterator's other
routes (the CAStride compose-fold, the descriptor walk, the CAStack and
per-fiber paths). `rake spec_ai_transfer` runs spec_ai that way, and
`CArray.__iter_by_transfer_only__` tells a test which run it is in.
`spec/spec_ai/test_iter_delivery_matrix.rb` walks parents × views × mask
five ways (one of them with two slab axes), read and write, and is the test the three runs are meant to
compare.

When you write a fast path, give it a name (an entry in the `CA_SC_*` list
and in `ca_shortcut_names`) and add `ca_fast_path(CA_SC_name)` to its
condition. Leave it off a
branch that only lends a pointer or drops to `memcpy` (the same code runs
either way), and off a branch that is the only way to keep a promise, such
as reading only the cells a view selects from a root that cannot lend its
memory.

When you delete or change behaviour, run `rake test` rather than one suite — a
unit pass alone has missed library-load failures and old-contract regressions
before (memory: run-tests-after-deletion).

## The bench / smoke discipline

For any performance work ([ch. 10](10_author_surface_overview.md), [ch. 12](12_mkkernel_dsl.md)):

- run under `CARRAY_DEV=1`;
- generate bench data with `{ |i| rand(...) }`, **never** `{ rand(...) }` (the
  arity-0 broadcast trap that turns a varied array into one repeated value);
- use sufficient iterations (50+/sample, median-of-7, warmup, GC.start interleave);
- **show the measured numbers and let the maintainer judge** — don't self-grade a
  result (memory: show-bench-dont-self-judge).

## Where to go next

- The generators in depth → [ch. 12](12_mkkernel_dsl.md), [ch. 14](14_call_cfunc.md).
- The kernel surface the smoke tests exercise → [ch. 11](11_kernel_iterator.md).

---
*When done, update the status row in [README](README.md).*
