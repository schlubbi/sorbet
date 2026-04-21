# Autoresearch: sorbet-runtime sig validation CPU optimization

## Goal
Reduce wall-clock time of sorbet-runtime's sig validation hot path. This is the code that runs on every sig-annotated method call in production Ruby applications.

## Initial Profile Analysis

### Baseline (Ruby 4.0.1, arm64-darwin)
- **50K iterations × 23 calls/iter = 1.15M sig validations**
- **wall_time_us: ~188,000** (~3.76µs per iteration, ~163ns per call)
- **total_objects: 300,001** (6 objects/iter, from kwargs path)
- **Allocations**: kwargs `arg_plus_kwargs` allocates 3 objects/call (splat Array + Hash extraction)

### Hot Paths by Cost
1. **Fast path (simple types)**: `is_a?` check + `bind_call` — very tight, ~100ns/call
2. **Nilable types**: `SimplePairUnion#valid?` — two `is_a?` checks, ~140ns/call
3. **Kwargs (slow path)**: `*args` splat + `each_args_value_type` — ~770ns/call, 3 allocs
4. **T.let**: type coercion + `valid?` check — ~115ns for simple, ~470ns for nilable
5. **T.must**: nil check — ~20ns (already very fast)
6. **Block params**: block-pass overhead — ~125-450ns depending on block type

### Allocation Breakdown
- `arg_plus_kwargs` (kwargs): 3 objects/call × 2 calls × 50K = 300K objects
  - `*args` splat creates an Array
  - kwargs hash gets separated out
  - Possibly an additional intermediate
- All other paths: ~0 allocations (already well-optimized)

## Optimization Ideas (ranked by expected impact)

### High Impact
1. **Generate specialized kwargs validators** — like the fast path does for positional args, generate code that takes kwargs directly instead of going through `*args` splat + `each_args_value_type`. This would eliminate 3 allocations per kwargs call and skip the iterator overhead.

2. **Optimize `T.let` for nilable types** — `T.let(nil, T.nilable(Integer))` is ~4x slower than `T.let(1, Integer)`. The slowness comes from `T::Utils.coerce` reconstructing the Union type. Could cache or specialize.

3. **Optimize `validate_call` for common kwargs patterns** — The slow path `validate_call` could be specialized for methods with only required kwargs (no rest, no optional).

### Medium Impact
4. **Reduce `bind_call` overhead** — The fast validators use `original_method.bind_call(self, ...)`. If we could avoid the bind entirely (e.g., store a callable directly), we'd save per-call overhead.

5. **Specialize `SimplePairUnion#valid?` for nilable** — When one of the pair is NilClass, we know `nil?` is faster than `is_a?(NilClass)`.

6. **Batch type checks for multi-arg methods** — Instead of checking args one at a time with individual `is_a?` calls, generate a single combined check.

### Lower Impact
7. **Use `instance_of?` instead of `is_a?` where safe** — For `Integer`, `String`, etc. where subclassing is rare, `instance_of?` is faster.

8. **Optimize `T.must` for non-nil fast path** — Already very fast at 20ns, but could potentially be inlined better.

## Files in Scope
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
