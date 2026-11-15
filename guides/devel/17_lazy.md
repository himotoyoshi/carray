# 17 Lazy evaluation

> **Status: draft.** Written through once; not yet re-verified against a live
> build. See [README](README.md) for conventions.

Lazy evaluation builds an **unevaluated expression tree** out of view objects and
materialises it on demand, so a chain like `a*b + c` can be computed in one fused
pass instead of allocating a temporary per operation. This chapter explains the
C-level machinery — the lazy view obj_types, how the tree is forced, and the
scratch arena. The Ruby-facing surface and performance break-even guidance
live in the user's guide (ch. 09).

## The tree is made of view objects

A lazy expression is not a special AST type — it is an ordinary CArray view chain
whose nodes are four lazy obj_types:

| Node | obj_type | File | Represents |
|------|----------|------|------------|
| CABinOp | `CA_OBJ_BINOP` | `ca_obj_binop.c` | a binary op (`a + b`) |
| CAMonOp | `CA_OBJ_MONOP` | `ca_obj_monop.c` | a unary op (`a.sin`) |
| CATriOp | `CA_OBJ_TRIOP` | `ca_obj_triop.c` | a ternary op (`a.fma(b, c)`, `a.clip(lo, hi)`) |
| CABinCmp | `CA_OBJ_BINCMP` | `ca_obj_bincmp.c` | a binary comparison (`a > b`) |
| CAMonCmp | `CA_OBJ_MONCMP` | `ca_obj_moncmp.c` | a unary comparison |

Each node holds its operand(s) (its parent(s)) and an **op-id** — a value of the
C enum `CA_MONOP_*` (`ca_monop_dispatch.h`) for the unary nodes or `CA_BINOP_*`
(`ca_binop_dispatch.h`) for the binary ones, stored in the node's `op_id` tail
field and mirrored to Ruby as the `OP_*` constants (`OP_NEG`, `OP_ADD`, …). It
names the operation deferred. Building `a.lazy * b + c` constructs a `CABinOp(OP_ADD)` whose left
parent is a `CABinOp(OP_MUL)` over `a` and `b`, and whose right parent is `c`.
Nothing has computed yet; the tree is just nodes pointing at operands.

Because these are views, they compose with the rest of the view algebra — a lazy
node can sit over a slice, a transpose, a scalar broadcast — and they obey the same
attach lifecycle. A scalar operand is represented as a CScalar broadcast with
element-stride 0, so `a.lazy + 1` needs no
temporary for the `1`.

## Forcing: how a tree becomes an entity

Three method names converge on "evaluate the tree into a real entity", with
different defaults — the distinction matters at the C level:

- **`copy`** always evaluates and returns a fresh entity (it owns data, always —
  [ch. 2](02_core_data_structures.md)).
- **`to_ca`** on an *entity or data view* is `self` (no work), but the five lazy
  types **override `to_ca` to mean `copy`** in `lib/carray/lazy.rb` — because a
  lazy view has no data yet, so "present me as a CArray" can only mean "evaluate
  me". This mirrors Ruby's `Enumerable#to_a` forcing a lazy enumerator.
- attaching the tree (the normal view attach, [ch. 4](04_attach_lifecycle.md))
  walks the operand chain and evaluates node by node into the buffer.

The evaluation walks the tree recursively: each node gathers its operands (which
may themselves be lazy, recursing), applies its opcode element-wise, and writes the
result. This is the fused pass — `a*b + c` reads `a`, `b`, `c` once and writes one
output, with no intermediate `a*b` array.

## The scratch arena

Recursive evaluation needs scratch buffers for intermediate operands, and a deep
chain acquires several at once. Allocating and freeing them per `to_ca` would
dominate the cost of small arrays. The **lazy arena** (`ext/carray_lazy.c`,
`ca_lazy_arena_enter` / `_leave`) is a slot-pool that keeps scratch buffers alive
across `to_ca` calls:

- it is a **slot pool**, not a single growable cursor: each `acquire` returns an
  independent `xmalloc`'d buffer that never moves, so simultaneous nested acquires
  (a deep CABinOp chain) hold stable pointers even as outer acquires grow the pool
  — a single-cursor stack would `realloc` and invalidate an inner pointer
  mid-kernel;
- the **first** `to_ca` pays the cold allocation; **subsequent** calls reuse warm
  slots;
- best-fit allocation keeps a small request (a mask scratch) from occupying a big
  slot;
- a request larger than every free slot **grows the largest free slot**; a new
  slot opens only while every warm one is in use, so the pool holds one buffer
  per scratch held at the same time, each as large as the largest request it has
  served;
- release happens in LIFO order in practice (acquire data, recurse into the right
  operand, unwind), which maximises reuse, though the pool does not require LIFO
  semantically.

Thread-safety is a non-goal here: the arena is global static state, consistent with
the project stance ([ch. 4](04_attach_lifecycle.md)).

## The two surfaces

`ext/carray_lazy.c` and `lib/carray/lazy.rb` expose two ways to build the same
tree:

- **`.lazy`** — a persistent lazy view; operations on it stay lazy until forced.
- **`CArray.fuse { ... }`** — reads the block's source, gives `.lazy` to every
  name in it that holds a CArray, and returns the expression as a lazy view.
  It is computed where it is used: stored, reduced, or forced with `to_ca`.

Neither materialises by itself. The measured fuse-vs-eager break-even and the
"small N, deep chain" cliff are covered in the user's guide.

## Cross-ndim is rejected in the lazy substrate too

The lazy substrate enforces the same broadcast rule as eager evaluation: two
operands of different `ndim` are an error, not a silent trailing-align. Size-1 axes
stretch; axes are never added implicitly. This is checked when the node is built,
so `a.lazy + b` with mismatched rank raises at construction, matching `a + b`
([ch. 6](06_view_algebra_and_castride.md),
`test_lazy_binop_p24.rb#test_cross_ndim_raise`). The integer-exponent `pow` has a
dedicated lazy fast path (`OP_IPOWER`, `ext/ca_op_ipower.c`).

## Adding a new lazy op

This section describes a change to carray's own sources. The op-id
values and the kernel tables are public, but the lookup and promotion
helpers it names (`ca_monop_kernel_lookup`, `ca_lazy_promote_monop`, …) are
carray's own and are declared only when carray itself is built. An extension
does not add a lazy op; it may put its own kernel into a slot of an existing
table at load time (`ca_monop_sin[CA_FLOAT64] = my_vector_sin;`), and the
eager and lazy forms of that operation then both use it.

A lazy op and its eager counterpart share one thing: the per-`data_type` **kernel
table**. mkkernel ([ch. 12](12_mkkernel_dsl.md)) emits the eager elementwise
kernels as arrays `ca_monop_<name>[CA_NTYPE]` / `ca_binop_<name>[CA_NTYPE]`; the
eager path and the lazy `CAMonOp` / `CABinOp` **both** index those same tables.
The only difference is *when*: the eager path applies the kernel immediately, while
the lazy node stores its `op_id` and calls the kernel at force time
(`ca_monop_kernel_lookup(op_id, in_data_type)` inside the CAMonOp attach/xfer
path, `ca_obj_monop.c`). So "adding a lazy op" is really "give the existing
op-id a lazy node", and once the kernel table exists the work is table-wiring, not
new gather code.

A builder refuses a type its table has no kernel for when the node is built,
through the eager operators' own part, `ca_op_refuse_unimplemented(operand,
data_type, eclass)` (`carray_internal.h`), naming the type eager would look in
(a boolean read as int64, an integer taken to float64 by a unary op), so the
two say the same; `spec/spec_ai/test_lazy_refuses_as_eager.rb` runs every
operator of the lazy tables over the types. The Ruby side of each operator is
a `def` written by `CArray.define_named_methods` from a template, so a refusal
inside it names the operator.

Taking a unary op as the example (the binary side is symmetric across
`ca_binop_dispatch.{h,c}` and `ca_obj_binop.c`):

1. **Add the enum member.** Append a `CA_MONOP_<NAME>` to the enum in
   `ca_monop_dispatch.h`. Assign it a fresh trailing value — the numbers are a
   stable ABI (Ruby constants and callers reference them), so never renumber an
   existing op. Cast ops live in their own range at `CA_MONOP_CAST_BASE` (100) and
   up; keep normal ops below it.

2. **Provide the kernel table.** Add `extern ca_monop_func_t ca_monop_<name>[CA_NTYPE];`
   to `ca_monop_dispatch.h` and register the op in the mkkernel generator so
   `carray_kernels.c` emits `ca_monop_<name>` ([ch. 12](12_mkkernel_dsl.md)). This
   is the same table the eager path uses — do not hand-write a parallel kernel.

3. **Wire the dispatch** in `ca_monop_dispatch.c`:
   - add `case CA_MONOP_<NAME>: return ca_monop_<name>[in_data_type];` to
     `ca_monop_kernel_lookup`;
   - classify its **output data_type**: a *preserve* op needs nothing (the default
     in `ca_lazy_promote_monop` returns the input data_type); a *widening* op
     (integer/boolean parent → `CA_FLOAT64`) must be recognised by
     `ca_monop_is_widening` — either land it inside the contiguous
     `CA_MONOP_WIDENING_BEGIN … END` range or add it to the explicit list in that
     predicate;
   - `ca_monop_kernel_input_data_type` then follows automatically: when the kernel
     wants a wider input than the parent supplies, the CAMonOp builder inserts a
     `CAMonOp(:cast_<data_type>)` node before this op (the "cast-before" route).

4. **Expose the Ruby constant.** In `Init_ca_obj_monop` (`ca_obj_monop.c`) add
   `rb_define_const(rb_cCAMonOp, "OP_<NAME>", INT2NUM(CA_MONOP_<NAME>));`. This is
   the `OP_*` name `lib/carray/lazy.rb` uses.

5. **Wire the Ruby surface.** In `lib/carray/lazy.rb`, add the method that builds a
   `CAMonOp` node with the new `OP_<NAME>` op-id (the lazy analogue of the eager
   method). No C changes beyond the above are needed — the node's attach path
   already routes any op-id through `ca_monop_kernel_lookup`.

Binary ops follow the same five steps against `ca_binop_dispatch.{h,c}` and
`ca_obj_binop.c` (`CA_BINOP_*` enum, `ca_binop_<name>[common_dt]` tables, the
`OP_*` constants on `CABinOp`). Triadic ops (`fma`, `fms`, `clip`) follow the
same pattern one arity up — `ca_triop_dispatch.{h,c}`, `ca_obj_triop.c`,
`CA_TRIOP_*` enum, `ca_triop_<name>[common_dt]` tables, `OP_*` constants on
`CATriOp` — dispatched from `LAZY_TRIOP_OP_IDS` in `lib/carray/lazy.rb`. An op
whose lazy evaluation can't be expressed as a straight kernel index — e.g. the
integer-exponent `pow` — gets a dedicated node path instead (`OP_IPOWER` /
`CA_BINOP_IPOWER`, `ext/ca_op_ipower.c`); the data-type-changing `arg` gets a
preserve-dtype primitive (`OP_ARG_I`) chain-composed with `cast_<float>` in
`lib/carray/lazy.rb`, same trick as `abs` / `imag`.

Two extra pitfalls to watch when adding a Ruby-facing op:

- **C-alias-snapshot trap.** `rb_define_alias` snapshots the target method
  entry at Init time. If the aliased canonical name is later redefined by
  `lib/carray/lazy.rb` for lazy dispatch, the alias keeps pointing at the
  original eager entry and silently falls to eager. Fix: `alias_method
  :<alias>, :<canonical>` in `lib/carray/lazy.rb` after the redefinition.
  Precedents in the file (`pow`, `add`/`sub`/`mul`/…) show the
  pattern.
- **Silent degradation review.** A missing lazy entry does not raise — the
  chain quietly materialises and runs eager. Ordinary users cannot tell, so
  the discipline is proactive: after adding any op or view class, sweep the
  coverage against the `LAZY_*_OP_IDS` tables.

## Handing an expression to another evaluator

CArray can always force a tree by walking it. A second evaluator — carray-jit
compiles the whole tree into one loop — is registered with
`CArray.expression_evaluator = obj` and asked first when an expression of at
least `CArray::Fusion::THRESHOLD` cells is forced. What it is given is a
**plan**: `CArray::Fusion.plan(view)` reads the tree into plain data
(`lib/carray/fusion.rb`). Its answer must be the one the walk would give.

A plan holds its nodes in evaluation order, the last being the result:

| node | meaning |
|---|---|
| `Op` | an operation reading the nodes in `args` |
| `Leaf` | the `index`-th array of `plan.leaves`, read at the cell being computed |
| `Shifted` | the same, read `offset` cells away (what `CArray#shift` makes); outside the array it is `fill` or masked, per `bounds` |
| `Const` | a scalar written into the expression |

An `Op` carries `kind` (`:monop`, `:binop`, `:triop`, `:moncmp`, `:bincmp`),
`name` (the operation as the kernels name it), `body` (its C from
`CArray.__kernel_body__`, with `#1`, `#2`, ... for the operands and the next
number for the result), `mask` (`:pass`, `:union`, `:kleene_or`,
`:kleene_and`, `:select`) and `trapping` (a masked cell must not be computed).
`trapping` is what `ca_op_raises_on_cell` answers for the node, the same
part the eager operators and the lazy views skip masked cells by: any op on
an object cell, an integer division, remainder or reciprocal by zero, and an
integer power of zero to a negative exponent. A new kernel that can raise on
a cell is added there and nowhere else (`rake cell_raise_check`).
A conversion between data types is a `:monop` named `cast_<type>` for the
type it converts to, its body keyed by the type it converts from. A lazy
`then_else` is the `:triop` `select`, masked where its condition is or where
the branch the condition chooses is (`:select`).

**The contract.** The node classes, kinds, names, mask rules and fields keep
the meaning they have. New ones are added; none is renamed or changes meaning.
An evaluator that meets something it does not know **declines** — its `call`
returns false and the walk computes the answer. It must not raise: an
evaluator that raises is unregistered for the rest of the process. An
exception CArray raises while lending the arrays (one carrying
`CArray::AddressBasis::Failure`, see ch. 21) is not the evaluator's, and does
not unregister it; nor does a destination that cannot hold the mask, which is
left to the walk without asking. Declining
is what lets CArray add to the plan without a new evaluator being released at
the same time — when the integer power became the node `ipow`, an older
carray-jit declined it and the walk answered.

A decline may come after the evaluator has written part of the destination (it
met a zero divisor half way), and the walk that follows may then raise. A store that raises may leave part of the destination written: its values and its mask after the raise are not specified.

Adding a lazy op therefore has one more step on this side: give it a spelling
the plan reads (the `*_BY_ID` tables in `fusion.rb`) and a body in
`__kernel_body__`. An op the plan cannot read is refused, and the expression is
walked — correct, but the evaluator never sees it.

## Where to go next

- The view algebra these nodes compose with → [ch. 6](06_view_algebra_and_castride.md).
- The attach lifecycle the force path runs through → [ch. 4](04_attach_lifecycle.md).
- The `to_ca` / `copy` semantics the force rules implement → [ch. 2](02_core_data_structures.md).

---
*When done, update the status row in [README](README.md).*
