# frozen_string_literal: true
# bench_sig_validation.rb — CPU autoresearch bench for sorbet-runtime sig validation
#
# Measures wall time of the most common sig validation patterns:
# - Simple type params (Integer, custom class)
# - Nilable type params
# - Kwargs
# - T.let / T.must
#
# This exercises the critical hot path that runs on every sig-annotated method call.

require_relative 'ar_metrics'

AR.setup do
  require_relative '../lib/sorbet-runtime'
end

# Set up benchmark classes and methods
module SigBench
  extend T::Sig

  class Example; end

  # Fast path: simple types, fixed arity
  sig { params(x: Integer).void }
  def self.integer_param(x); end

  sig { params(x: Example).void }
  def self.class_param(x); end

  # Nilable path
  sig { params(x: T.nilable(Integer)).void }
  def self.nilable_param(x); end

  sig { params(x: T.nilable(Example)).void }
  def self.nilable_class_param(x); end

  # Returns path
  sig { params(x: Integer).returns(Integer) }
  def self.returns_integer(x); x; end

  sig { params(x: Example).returns(T.anything) }
  def self.returns_anything(x); x; end

  # Kwargs (slow path - uses *args splat)
  sig { params(s: Symbol, x: Integer, y: Integer).void }
  def self.kwargs_method(s, x:, y: 0); end

  # Multi-arg fast path
  sig { params(a: Integer, b: Integer, c: Integer).void }
  def self.three_args(a, b, c); end

  # High-arity fast path (5+ args, previously fell through to slow path)
  sig { params(a: Integer, b: Integer, c: Integer, d: Integer, e: Integer).returns(Integer) }
  def self.five_args(a, b, c, d, e); a; end

  sig { params(a: Integer, b: Integer, c: Integer, d: Integer, e: Integer, f: Integer, g: Integer, h: Integer).void }
  def self.eight_args(a, b, c, d, e, f, g, h); end

  # No args
  sig { returns(Integer) }
  def self.no_args; 42; end

  # Block params
  sig { params(x: Integer, blk: T.nilable(T.proc.void)).void }
  def self.with_nilable_block(x, &blk); end

  # Union/complex types (medium path)
  sig { params(x: T.any(Integer, String)).void }
  def self.union_param(x); end

  # T.cast target
  sig { params(x: T.untyped).returns(Integer) }
  def self.cast_target(x); T.cast(x, Integer); end

  # Rest args (true slow path — cannot be optimized with eval)
  sig { params(args: Integer).void }
  def self.rest_args(*args); end

  # Optional positional args (specialized validator — avoids *args splat)
  sig { params(a: Integer, b: String).returns(String) }
  def self.opt_positional(a, b="hello"); "ok"; end

  sig { params(a: Integer, b: String, c: Float).returns(String) }
  def self.opt_positional3(a, b="hi", c=1.0); "ok"; end

  # Instance method (verify same perf as class methods)
  class InstanceExample
    extend T::Sig
    sig { params(x: Integer).returns(Integer) }
    def run(x); x; end
  end

  # Nilable return (nilable_fast return path)
  sig { params(x: T.nilable(Integer)).returns(T.nilable(Integer)) }
  def self.nilable_return(x); x; end
end

EXAMPLE = SigBench::Example.new
BENCH_INSTANCE = SigBench::InstanceExample.new
MY_PROC = proc {}
N = 50_000

# Correctness check: ensure sigs are actually being validated
AR.correctness do
  # Verify type checking is active by checking that wrong types raise
  raised = false
  begin
    SigBench.integer_param("not an integer")
  rescue TypeError
    raised = true
  end
  raised
end

AR.bench(n_iter: N, warmup: 2000) do
  # Simple type validation (fast path)
  SigBench.integer_param(1)
  SigBench.integer_param(2)
  SigBench.class_param(EXAMPLE)
  SigBench.class_param(EXAMPLE)

  # Nilable types
  SigBench.nilable_param(nil)
  SigBench.nilable_param(1)
  SigBench.nilable_class_param(nil)
  SigBench.nilable_class_param(EXAMPLE)

  # Returns checking
  SigBench.returns_integer(1)
  SigBench.returns_anything(EXAMPLE)

  # Kwargs (slow path)
  SigBench.kwargs_method(:foo, x: 1, y: 2)
  SigBench.kwargs_method(:bar, x: 1)

  # Multi-arg
  SigBench.three_args(1, 2, 3)

  # High-arity
  SigBench.five_args(1, 2, 3, 4, 5)
  SigBench.eight_args(1, 2, 3, 4, 5, 6, 7, 8)

  # No args
  SigBench.no_args

  # Block
  SigBench.with_nilable_block(1)
  SigBench.with_nilable_block(1, &MY_PROC)

  # Union/complex types
  SigBench.union_param(1)
  SigBench.union_param("hello")

  # T.cast
  SigBench.cast_target(42)

  # Rest args (slow path)
  SigBench.rest_args(1, 2, 3)

  # Optional positional
  SigBench.opt_positional(1, "world")
  SigBench.opt_positional(1)
  SigBench.opt_positional3(1, "x", 2.0)
  SigBench.opt_positional3(1)

  # Instance method
  BENCH_INSTANCE.run(1)

  # Nilable return
  SigBench.nilable_return(1)
  SigBench.nilable_return(nil)

  # T.let / T.must
  T.let(1, Integer)
  T.let(nil, T.nilable(Integer))
  T.let(EXAMPLE, SigBench::Example)
  T.must(1)
  T.must(false)
end

AR.emit
