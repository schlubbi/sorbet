# Ideas Queue

## High Impact — kwargs slow path elimination

- [x] Generate specialized kwargs validators (like fast path) that accept keyword args directly instead of `*args` splat. The slow path `create_validator_slow_skip_block_type` uses `|*args, &blk|` which allocates an Array on every call. A generated validator like `|s, x:, y: ARG_NOT_PROVIDED, &blk|` would eliminate 3 allocs/call and skip `each_args_value_type`. **KEEP: -33.2% wall_time, -66.7% allocs**
- [x] Optimize `each_args_value_type` kwargs separation — line 198 of signature.rb does `args[-1].is_a?(Hash)` on every slow-path call even when `@kwarg_types.empty?`. Short-circuit when no kwargs declared. **SUBSUMED by kwargs specialization**
- [x] Generate medium-speed kwargs validators for methods with mixed positional + keyword args where kwarg types are Simple (just `is_a?` checks on named params). **SUBSUMED by kwargs specialization**

## High Impact — nilable / union fast paths

- [x] Kwargs forwarding: already optimal (explicit is 38% faster than splat): when one raw_type is NilClass, check `obj.nil?` before `obj.is_a?(@raw_other)` — `nil?` is faster than `is_a?(NilClass)` as it avoids class hierarchy walk.
- [x] Generate nilable-aware fast validators: for `sig { params(x: T.nilable(Integer)).void }`, generate `unless arg0.nil? || arg0.is_a?(Integer)` instead of going through medium path `arg0_type.valid?(arg0)`.
- [x] Cache `T.nilable(X)` type objects more aggressively — `Simple#to_nilable` already memoizes, but `T.let(nil, T.nilable(Integer))` still calls `T::Utils.coerce` which may reconstruct.

## High Impact — T.let / T.cast optimization

- [x] Optimize T.let fast path (discarded: +6.2% YJIT branch penalty) — skip `coerce_and_check_module_types` when `type` is already a `T::Types::Base` (currently always goes through coercion).
- [~] Fast-path T.let for Simple types: `T.let(x, Integer)` could inline to `raise unless x.is_a?(Integer)` without going through the full cast machinery.
- [x] Cache the coerced type in T.let call sites — the same `T.let(val, SomeType)` call site always passes the same type, so the coercion result could be memoized.

## Medium Impact — validator generation improvements

- [x] Extend fast/medium validators to arity 5-7 (unclear: bench modified, re-run later) — currently capped at 4 args; methods with 5+ positional args fall to slow path with `*args` splat.
- [ ] Generate validators that skip return type check when return is T.anything/T.untyped — the `return_is_ignorable` check happens at wrap time but the generated medium validators still call `return_type.valid?`.
- [ ] Reduce code size of generated validators — the 10 blank "PRY message" lines in every generated method bloat method objects. Could they be a single comment?

## Medium Impact — sig registration (boot time)

- [ ] Optimize `_on_method_added` — currently creates a lambda wrapping `run_sig` for lazy execution. For methods that will definitely be called, could we eagerly run the sig block?
- [ ] Reduce DeclBuilder allocation overhead — `DeclarationBlock = Struct.new(...)` allocates on every sig declaration. Could use a frozen array or reuse a thread-local builder.
- [ ] Optimize `replace_method` in `_on_method_added` — the initial slow wrapper is replaced on first call; could we make the replacement faster?

## Lower Impact — micro-optimizations

- [ ] Use `equal?` for NilClass comparison in `unwrap_nilable` and similar — `@raw_a.equal?(NilClass)` is already used in some places but `type == T::Utils::Nilable::NIL_TYPE` uses `==` elsewhere.
- [ ] Audit `Hash.new` in hot paths — `@kwarg_types` in Signature uses a regular Hash; pre-sizing with `Hash.new(capacity: N)` where N matches typical kwarg count.
- [ ] `String#freeze` audit — ensure all string literals in error paths are frozen (already `frozen_string_literal: true` but interpolated strings may allocate).
- [x] Use `instance_of?` instead of `is_a?` in fast validators where the type is a leaf class (Integer, String, Symbol, Float, NilClass, TrueClass, FalseClass) — avoids ancestor chain walk.

## Speculative

- [ ] Investigate whether `define_method` closures in generated validators cause YJIT deopt churn vs `module_eval` with string code — the fast path already uses `def_with_visibility` which uses `module_eval`.
- [ ] Profile the `method_sig.bind` check in validate_call — it's checked on every slow-path call but bind is rare. Could we split into bind/no-bind variants?
- [x] Explore using `...` (forward-all) syntax in slow-path wrappers on Ruby 3.1+ to avoid `*args` splat allocation.

## Byroot-derived ideas (from pi playbooks)

- [ ] Audit YJIT deopt stats: run `RubyVM::YJIT.runtime_stats[:deopts]` before/after hot path — are there deopt hotspots in validate_call or wrap_method_if_needed? Shape instability from dynamic method replacement?
- [ ] Check if `_on_method_added` replacing methods causes YJIT invalidation churn — each `replace_method` call changes a method entry, potentially triggering `:invalidation_count` spikes.
- [ ] Hash pre-sizing: `@kwarg_types` and `@arg_types` in Signature are built incrementally; if the sig declares N params, pre-size with `Hash.new(capacity: N)`.
- [ ] Guard clause reordering in `wrap_method_if_needed` (call_validation.rb:70-117) — put the most common case (fast path, simple types, arity 0-4) first in the conditional chain so the branch predictor wins.
- [ ] Eliminate `respond_to?(:attached_object)` call in `validate_call` line 311 — this runs on every singleton method validation. Cache the result or use a version check.
- [ ] [WILD CARD] Try replacing the entire slow-path validator with a single `module_eval`'d string method that hard-codes all param checks inline — no iteration, no `each_args_value_type`, no dynamic dispatch.
- [ ] [WILD CARD] Explore structural sharing in Signature — methods with identical param types could share a single Signature object (interning, like Ruby's frozen string dedup).
- [ ] Run baseline with AR_REPS=20 to tighten noise band before hill-climbing (current band: 1.3%, want <0.5%)

## Ebook-sourced ideas

### From "Ruby Performance Optimization" (Pragmatic Programmers)
- [ ] Audit iterator patterns in hot paths — Ruby iterators create temporary objects behind the scenes. `each_args_value_type` in signature.rb iterates `@arg_types` on every slow-path call; could be replaced with a while loop + index for zero-alloc iteration (p.25: "iterators, being functions, can and will create temporary objects behind the scenes")
- [ ] Free objects from collections during iteration — if any validator path builds a temporary array/hash and iterates it, shift elements as you go rather than holding the entire collection in memory during iteration (p.26)
- [ ] Audit `String.new` / string concatenation in error message paths — `report_error` likely builds strings per-call even on the happy path; ensure error message construction is fully lazy (p.17: modify arrays/hashes in place)

### From byroot's "Frozen String Literals: Past, Present, Future?"
- [ ] Verify all sorbet-runtime files have `# frozen_string_literal: true` — byroot measured 8-9% speedup on Lobsters from frozen strings. Any file without the pragma that creates string literals in hot paths leaks allocations (byroot: "frozen string literals make Lobsters 8-9% faster")
- [ ] Audit string literal usage in validator code generation (the `eval`'d Procs) — strings created inside eval'd code may not inherit the outer file's frozen_string_literal pragma

### From byroot's JSON optimization series
- [ ] Consider constant-hoisting for repeated lookups — if `T::Private::Types::Void::VOID` or `KWARGS_NOT_PROVIDED` are resolved dynamically per call, hoist to a local variable at validator creation time to avoid constant path traversal (byroot JSON Part 7: constant lookup overhead)
- [ ] Pre-size any Hash that's built incrementally in hot paths — `method_sig.kwarg_types` iteration builds intermediate data structures; pre-sized hashes avoid rehashing (byroot JSON Part 7: Hash.new(capacity: N))

### From "The Art of Writing Efficient Programs" + general perf literature
- [ ] Benchmark the closure size of generated validator Procs — each define_method closure captures its binding; if the captured scope has unnecessary locals, they prevent GC of those objects. The `_eval_kwargs_validator` helper was added specifically to minimize closure captures — verify other validator paths do the same
- [ ] Profile instruction cache effects — the many generated validator methods may cause icache pressure. Consider whether fewer, more generic validators with branch-on-type could be more icache-friendly than many specialized ones (tradeoff: branches vs icache, context-dependent)

### From "Latency" (Manning) + allocation reduction patterns
- [ ] Object pooling for Signature metadata — if Signature objects are created per-method-definition, consider interning/pooling for methods with identical type signatures. Same arg types → same Signature (p.165: "avoiding memory allocation with static allocation or object pooling")
- [~] Extend alias_method approach to fast/medium validators — if bind_call overhead also affects positional-only forwarding (unlikely for 0-alloc positional bind_call, but verify), the alias pattern could save ~30ns per call for ALL tiers
- [x] Skip &blk forwarding when method doesn't use blocks (iseq detection) — **KEEP: Removed early-return for :block params in _method_needs_block_forwarding?, iseq analysis alone correctly detects all usage. 63% reduction for unused-block methods (60ns→22ns). Run 36.**

## Explored this session (diminishing returns confirmed)

- [x] `equal?` vs `is_a?` for boolean checks — identical in YJIT (~1-2% noise)
- [x] `T.must` nil? alternative — identical performance
- [x] `case/when` for union checks — 12% SLOWER than `is_a? || is_a?`
- [x] `module_exec` vs `send` for define_method — only 4% difference, not worth risk
- [x] `while` loop vs `each` iteration — `each` is slightly FASTER in YJIT Ruby 4.0
- [x] eval frozen_string_literal inheritance — eval does NOT inherit pragma, but no hot-path strings
- [x] Signature.new optimization — boot-time only, no per-call impact
- [x] T::Types::Simple pool — already uses WeakMap cache
- [x] `alias_method` for alias installation — can't use because original already replaced
- [x] `define_method(name, proc)` vs `define_method(name, &proc)` — &proc form is 18% faster (NEVER change)

## Boot-time optimizations (this session)

- [x] Use `Method#arity >= 0` instead of `parameters.all?` for fixed-arity check — 15-20x faster per method. Run 37.
- [x] Use Signature data instead of `Method#parameters` in kwargs validator — avoids Array-of-Arrays allocation. Run 38.
- [x] Cache `DeclState.current` in `_on_method_added` local variable — saves 2-3 Thread.current lookups per method. Run 39.
