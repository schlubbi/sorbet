# frozen_string_literal: true
# bench_boot_time.rb — Measures sig definition + first-call (lazy resolution) cost
#
# This benchmarks the setup/boot path:
#   sig { ... } → _on_method_added → (deferred) → first_call → run_sig → Signature.new → wrap_method_if_needed
#
# In real Rails apps, thousands of sigs are defined at boot. This bench
# measures how long it takes to define sig'd classes and invoke each method once.

require_relative 'ar_metrics'

AR.setup do
  require_relative '../lib/sorbet-runtime'
end

# Correctness: verify that sigs are actually being applied
AR.correctness do
  klass = Class.new do
    extend T::Sig
    sig { params(x: Integer).returns(Integer) }
    def run(x); x; end
  end
  raised = false
  begin
    klass.new.run("bad")
  rescue TypeError
    raised = true
  end
  raised
end

# The boot-time bench: define N classes, each with several sig'd methods, then call each once.
# This measures:
#   1. sig declaration overhead (DeclBuilder, Struct allocation)
#   2. Lazy sig resolution on first call (run_sig → Signature.new)
#   3. Validator creation (wrap_method_if_needed → create_validator_method → eval)
N_CLASSES = Integer(ENV.fetch('BOOT_CLASSES', 200))

AR.bench(n_iter: N_CLASSES, warmup: 0, reps: Integer(ENV.fetch('AR_REPS', 3))) do
  klass = Class.new do
    extend T::Sig

    # Simple 1-arg method
    sig { params(x: Integer).returns(Integer) }
    def simple(x); x; end

    # 3-arg void method
    sig { params(a: Integer, b: String, c: Float).void }
    def three_args(a, b, c); end

    # Nilable param
    sig { params(x: T.nilable(Integer)).void }
    def nilable_param(x); end

    # Kwargs method
    sig { params(name: String, age: Integer).void }
    def kwargs_method(name:, age: 0); end

    # Returns checking
    sig { params(x: Integer).returns(String) }
    def to_s_method(x); x.to_s; end
  end

  obj = klass.new

  # Trigger lazy sig resolution + validator creation
  obj.simple(1)
  obj.three_args(1, "s", 1.0)
  obj.nilable_param(nil)
  obj.kwargs_method(name: "test")
  obj.to_s_method(42)
end

AR.emit
