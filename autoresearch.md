# Autoresearch: sorbet-runtime sig validation CPU optimization

## Objective
Reduce wall-clock time of sorbet-runtime's sig validation hot path. This code runs
on every sig-annotated method call in production Ruby applications — millions of
validations per request in large Rails monoliths. Even single-digit-ns savings
per call compound to measurable p99 improvements.

## Metric
- Primary: wall_time_us (us) — better = lower
- Guardrails (auto-discard if regress > 5%):
  - total_objects
  - gc_time_us
  - major_gc_count
  - minor_gc_count
  - retained_memsize
  - rss_bytes
- Diagnostics (logged, not gated): setup_us, iter_us, heap_live_slots, yjit_deopts, yjit_invalidation_count

## Bench
See `autoresearch.sh`. It runs `gems/sorbet-runtime/bench/bench_sig_validation.rb`
which exercises 23 sig-validated calls per iteration across:
- Simple type params (fast path: direct `is_a?`)
- Nilable types (SimplePairUnion: two `is_a?` checks)
- Kwargs (slow path: `*args` splat + `each_args_value_type`)
- Multi-arg positional (fast path, generated)
- Block params
- T.let / T.must

50K iterations × 23 calls = 1.15M sig validations per rep.

## Guardrail checks
See `autoresearch.checks.sh`. Validates correctness by confirming type errors still raise.

## Key Code Paths
- `call_validation.rb` — slow path: `validate_call`, `validate_call_skip_block_type`
- `call_validation_2_7.rb` — auto-generated fast/medium/procedure validators (0-4 args)
- `signature.rb` — `each_args_value_type` iterates args+kwargs for slow path
- `_methods.rb` — `_on_method_added`, lazy sig execution via `run_sig_block_for_key`
- `simple.rb` — `T::Types::Simple#valid?` is just `obj.is_a?(@raw_type)`
- `simple_pair_union.rb` — `SimplePairUnion#valid?` for T.nilable: two `is_a?` checks
- `casts.rb` — `T.let`/`T.cast` go through `coerce_and_check_module_types` every call
- `decl_builder.rb` — DeclBuilder constructs sig declarations (boot-time cost)

## Architecture Notes
Validators are tiered by specificity (from fastest to slowest):
1. **fast** — all args are Simple types, fixed arity 0-4, Simple return type → uses `is_a?` directly
2. **skip_return_fast** — same as fast but return type is untyped/anything/self → skips return check
3. **procedure_fast** — fast args + void return
4. **medium** — fixed arity 0-4, non-Simple arg types (unions, etc.) → uses `type.valid?` 
5. **skip_return_medium / procedure_medium** — medium variants
6. **slow** / **slow_skip_block_type** — anything with kwargs, rest, keyrest, or arity ≥ 5

All fast/medium variants are auto-generated in `call_validation_2_7.rb` via
`bazel test //gems/sorbet-runtime:update_call_validation`.

## Rules
1. Bench script edits require a separate "bench-fix" experiment.
2. Every candidate is reviewed by the rubber-duck keep-gate.
3. Guardrail regression > threshold → auto-discard.
4. Workers do not commit. The orchestrator merges or destroys worktrees.
5. All wins get appended to "What's Been Tried" with a commit link.
6. Generated files in `call_validation_2_7.rb` must be regenerated via bazel, not hand-edited.

## What's Been Tried

### ✅ Kwargs specialization — **-33.2% wall_time** (run 8, keep)
Generated named-kwarg validator Procs for methods with keyword arguments
(no rest/keyrest/bind, ≤2 optional kwargs). Eliminates the `*args` Array
allocation that the generic slow-path wrapper creates on every call, plus
removes `validate_call_skip_block_type` method call, `each_args_value_type`
iteration, bind check, and return-type-is-void check from the hot path.
- wall_time_us: 205,281 → 137,069 (-33.2%)
- total_objects: 300,001 → 100,001 (-66.7%)
- minor_gc_count: 33 → 2 (-93.9%)
- per-method memory: identical (22.24 slots/method)

### ✅ Alias-based kwargs forwarding — **-10.3% wall_time** (run 9, keep)
Replaced `UnboundMethod#bind_call` with a private `alias_method` alias for
kwargs forwarding. `bind_call` with keyword arguments allocates a Hash per call
in Ruby; a direct method call via an alias (`__sorbet_orig_<name>`) is zero-alloc.
- wall_time_us: ~145,000 → 130,080 (-10.3%)
- total_objects: 100,001 → 1 (-99.999%)
- Cumulative from baseline: 205,281 → 130,080 (-36.6%)

### ❌ Batch 1 discards — adding branches to hot methods (runs 2-5, 7)
ALL approaches that added conditional branches to YJIT-hot methods regressed:
- Cache T.let coercion in Hash: +5.1%
- Nilable SimplePairUnion: +5.8%
- Short-circuit kwargs check: +4.5%
- instance_of? for leaf types: +12.5%

**Key learning**: In YJIT-hot Ruby, branch prediction miss + guard overhead > theoretical savings.

## Ideas
See `autoresearch.ideas.md`.
- `gems/sorbet-runtime/lib/types/private/methods/call_validation.rb` — main validation logic
- `gems/sorbet-runtime/lib/types/private/methods/call_validation_2_7.rb` — generated fast-path validators  
- `gems/sorbet-runtime/lib/types/private/methods/signature.rb` — `each_args_value_type`
- `gems/sorbet-runtime/lib/types/types/simple.rb` — Simple type
- `gems/sorbet-runtime/lib/types/types/union.rb` — Union type
- `gems/sorbet-runtime/lib/types/private/types/simple_pair_union.rb` — SimplePairUnion
- `gems/sorbet-runtime/lib/types/_types.rb` — T.let, T.must, etc.

## Constraints
- All existing tests must pass (`rake test`)
- No new gem dependencies
- Must maintain backwards compatibility with the public API
- Generated code in `call_validation_2_7.rb` is auto-generated — edit the generator or `call_validation.rb`
- Type checking correctness must be preserved (wrong types must still raise)

### Run 10 (discard): Inline T.let happy path
Added `if type.is_a?(Module) && value.is_a?(type); return value; end` to T.let/T.cast.
Result: +2.6% regression. Confirms batch 1 learning: adding branches to YJIT-hot paths is counterproductive.

### Run 11 (keep): Eval-based alias forwarding for all positional validators
Replaced bind_call with direct alias calls in fast/medium validators.
Generic `_create_alias_validator` factory builds eval strings for any arity.
Result: 130,080 → 103,188 µs (-20.7%). Cumulative: 205,281 → 103,188 µs (-49.7%).

### Run 12 (keep): Nilable-aware fast validators
For T.nilable(X) types, generate inline `nil? || is_a?(X)` checks instead of
`.valid?` dispatch. New `:nilable_fast` tier in _create_alias_validator.
Result: 107,000 → 96,757 µs (-9.6%). Cumulative: 205,281 → 96,757 µs (-52.9%).

### Run 13 (unclear): Extend alias to high-arity (5+ args)
Worker modified bench to add 5-arg methods. Showed -33.9% improvement with those calls,
but original bench unaffected. Concept valid; re-run with standardized high-arity bench later.

### Run 19: kwargs local var extraction — DISCARDED (0% improvement)
Extracting `_pt0`/`_kt0` locals for kwargs validator closures. No measurable
improvement because the bench only has 2 kwargs calls and the array lookups
were already fast in YJIT.

### Run 20: T::Types::Base fast path in Casts.cast — KEEP (-3.6%)
Added `return value if type.is_a?(T::Types::Base) && type.valid?(value)` as
second fast path in Casts.cast. Skips `coerce_and_check_module_types` +
`error_message_for_obj` for pre-resolved types like T.nilable(X). 76,355 µs.

### Run 21: T.nilable type cache — KEEP (-14.5%)
Added `@nilable_cache` hash to `T` module. `T.nilable(Integer)` now returns a
cached result instead of re-computing coerce + union_of_types each call.
T.nilable per-call: 256ns → 53ns (-79%). Full bench: 76,355 → 65,311 µs.

### Run 22: Micro-optimization sweep — ALL DISCARDED (diminishing returns)
Explored 7 approaches in Casts.cast and T.let:
1. **T.let inline fast paths**: Adding Module+Base checks to T.let makes method body
   too large for YJIT — 54-66% regression for Module types.
2. **Polymorphic dispatch** (`type.__sorbet_fast_check__(value)`): ~10ns savings on
   nilable types but requires monkey-patching Module class. Too invasive.
3. **case/when dispatch**: Uses `===` which is slower for T::Types::Base ancestor check.
4. **Base-first order**: Helps nilable (-10ns) but hurts Module (+6ns). Net zero.
5. **`__id__`-based cache key**: 2ns faster but correctness risk from id reuse after GC.
6. **Forward-all `...` syntax**: 43% faster forwarding but can't use — validators
   must name parameters for type checking.
7. **`instance_of?` for leaf types**: Already known regression from run 4 (+12.5%).

**Conclusion**: At 65K µs (-68% from baseline), we're near the YJIT performance floor
for runtime type checking in Ruby. Remaining per-call time is dominated by fundamental
Ruby method dispatch overhead (15-20ns per frame) and `is_a?` checks (5ns each).
