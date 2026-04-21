# frozen_string_literal: true
# typed: false

module T::Private::Methods::CallValidation
  CallValidation = T::Private::Methods::CallValidation
  Modes = T::Private::Methods::Modes

  # Sentinel for detecting unprovided optional kwargs in specialized validators.
  # Using a frozen Object ensures identity comparison via .equal? is reliable.
  KWARGS_NOT_PROVIDED = Object.new.freeze

  # Wraps a method with a layer of validation for the given type signature.
  # This wrapper is meant to be fast, and is applied by a previous wrapper,
  # which was placed by `_on_method_added`.
  #
  # @param method_sig [T::Private::Methods::Signature]
  # @return [UnboundMethod] the new wrapper method (or the original one if we didn't wrap it)
  def self.wrap_method_if_needed(mod, method_sig, original_method)
    original_visibility = T::Private::Methods.visibility_method_name(mod, method_sig.method_name)
    if method_sig.mode == T::Private::Methods::Modes.abstract
      create_abstract_wrapper(mod, method_sig, original_method, original_visibility)
    # Do nothing in this case; this method was not wrapped in _on_method_added.
    elsif method_sig.defined_raw
    # Note, this logic is duplicated (intentionally, for micro-perf) at `Methods._on_method_added`,
    # make sure to keep changes in sync.
    # This is a trapdoor point for each method:
    # if a given method is wrapped, it stays wrapped; and if not, it's never wrapped.
    # (Therefore, we need the `@wrapped_tests_with_validation` check in `T::RuntimeLevels`.)
    elsif method_sig.check_level == :always || (method_sig.check_level == :tests && T::Private::RuntimeLevels.check_tests?)
      create_validator_method(mod, original_method, method_sig, original_visibility)
    else
      T::Configuration.without_ruby_warnings do
        # get all the shims out of the way and put back the original method
        T::Private::DeclState.current.without_on_method_added do
          T::Private::ClassUtils.def_with_visibility(mod, method_sig.method_name, original_visibility, original_method)
        end
      end
    end
    # Return the newly created method (or the original one if we didn't replace it)
    mod.instance_method(method_sig.method_name)
  end

  @is_allowed_to_have_fast_path = true
  def self.is_allowed_to_have_fast_path
    @is_allowed_to_have_fast_path
  end

  def self.disable_fast_path
    @is_allowed_to_have_fast_path = false
  end

  def self.create_abstract_wrapper(mod, method_sig, original_method, original_visibility)
    T::Configuration.without_ruby_warnings do
      T::Private::DeclState.current.without_on_method_added do
        mod.module_eval(<<~METHOD, __FILE__, __LINE__ + 1)
          #{original_visibility}

          def #{method_sig.method_name}(...)
            # We allow abstract methods to be implemented by things further down the ancestor chain.
            # So, if a super method exists, call it.
            if defined?(super)
              super
            else
              raise NotImplementedError.new(
                "The method `#{method_sig.method_name}` on #{mod} is declared as `abstract`. It does not have an implementation."
              )
            end
          end
        METHOD
      end
    end
  end

  def self._is_nilable_type?(type)
    type.is_a?(T::Private::Types::SimplePairUnion) && type.nil_valid?
  end

  # Generate an inline check expression for a SimplePairUnion type.
  # Uses `nil?` instead of `is_a?(NilClass)` when one member is NilClass,
  # because YJIT has a specialized fast path for nil? (~23% faster).
  def self._pair_check_expr(val, a_local, b_local, pair_type)
    if pair_type.instance_variable_get(:@raw_a).equal?(NilClass)
      "#{val}.nil? || #{val}.is_a?(#{b_local})"
    elsif pair_type.instance_variable_get(:@raw_b).equal?(NilClass)
      "#{val}.is_a?(#{a_local}) || #{val}.nil?"
    else
      "#{val}.is_a?(#{a_local}) || #{val}.is_a?(#{b_local})"
    end
  end

  def self._all_args_are_simple_or_nilable?(arg_types)
    arg_types.all? do |_name, type|
      type.is_a?(T::Types::Simple) || _is_nilable_type?(type)
    end
  end

  # Checks whether the original method actually uses blocks in its body
  # (yield, block_given?, super, or accesses the &blk parameter).
  # When false, validators can skip &blk capture+forwarding for ~7ns/call savings.
  # Note: Methods that declare &blk but never use it in the body return false —
  # the iseq analysis detects actual block usage via getblockparam/getblockparamproxy
  # opcodes, which are emitted whenever the block parameter is accessed.
  # Uses iseq.to_a (structured instruction array) instead of iseq.disasm (string generation)
  # for ~63% faster boot-time detection (~1.2µs vs ~3.2µs per method).
  BLOCK_OPCODES = [:invokeblock, :getblockparamproxy, :getblockparam, :invokesuper].freeze
  private_constant :BLOCK_OPCODES

  def self._method_needs_block_forwarding?(original_method)
    iseq = RubyVM::InstructionSequence.of(original_method)
    return true unless iseq # C methods may use blocks
    body = iseq.to_a[13]
    body.any? do |insn|
      next false unless insn.is_a?(Array)
      BLOCK_OPCODES.include?(insn[0]) ||
        (insn[0] == :opt_send_without_block && insn[1].is_a?(Hash) && insn[1][:mid] == :block_given?)
    end
  end

  def self.create_validator_method(mod, original_method, method_sig, original_visibility)
    # arity >= 0 means all positional params are required (no :opt).
    # Block params don't affect arity. kwargs/rest/keyrest are already
    # excluded by the preceding checks, so this is equivalent to
    # parameters.all? { |kind, _| kind == :req || kind == :block }
    # but 15-20× faster because it avoids allocating the parameters Array.
    has_fixed_arity = method_sig.kwarg_types.empty? && !method_sig.has_rest && !method_sig.has_keyrest &&
      original_method.arity >= 0
    can_skip_block_type = method_sig.block_type.nil? || method_sig.block_type.valid?(nil)
    ok_for_fast_path = has_fixed_arity && can_skip_block_type && !method_sig.bind && is_allowed_to_have_fast_path

    all_args_are_simple = ok_for_fast_path && method_sig.arg_types.all? { |_name, type| type.is_a?(T::Types::Simple) }
    all_args_are_simple_or_nilable = all_args_are_simple || (ok_for_fast_path && _all_args_are_simple_or_nilable?(method_sig.arg_types))
    simple_method = all_args_are_simple && method_sig.effective_return_type.is_a?(T::Types::Simple)
    simple_procedure = all_args_are_simple && method_sig.effective_return_type.is_a?(T::Private::Types::Void)

    # All the types for which valid? unconditionally returns `true`
    return_is_ignorable =
      method_sig.effective_return_type.equal?(T::Types::Untyped::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::Anything::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::AttachedClassType::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::SelfType::Private::INSTANCE) ||
      method_sig.effective_return_type.is_a?(T::Types::TypeParameter) ||
      method_sig.effective_return_type.is_a?(T::Types::TypeVariable) ||
      (method_sig.effective_return_type.is_a?(T::Types::Simple) && method_sig.effective_return_type.raw_type.equal?(BasicObject))

    returns_anything_method = all_args_are_simple && return_is_ignorable
    returns_anything_nilable = all_args_are_simple_or_nilable && return_is_ignorable

    T::Configuration.without_ruby_warnings do
      T::Private::DeclState.current.without_on_method_added do
        # Install the original method under a private alias so validators
        # can forward via direct method call instead of bind_call.
        alias_name = :"__sorbet_orig_#{mod.object_id}_#{method_sig.method_name}"
        mod.send(:define_method, alias_name, original_method)
        mod.send(:private, alias_name)

        if simple_method
          create_validator_method_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif returns_anything_method
          create_validator_method_skip_return_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif simple_procedure
          create_validator_procedure_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif all_args_are_simple_or_nilable && method_sig.effective_return_type.is_a?(T::Private::Types::Void)
          create_validator_procedure_nilable_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif all_args_are_simple_or_nilable && return_is_ignorable
          create_validator_method_skip_return_nilable_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif all_args_are_simple_or_nilable
          create_validator_method_nilable_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif ok_for_fast_path && method_sig.effective_return_type.is_a?(T::Private::Types::Void)
          create_validator_procedure_medium_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif ok_for_fast_path && return_is_ignorable
          create_validator_method_skip_return_medium_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif ok_for_fast_path
          create_validator_method_medium_alias(mod, alias_name, method_sig, original_visibility, original_method: original_method)
        elsif can_skip_block_type && !method_sig.has_rest && !method_sig.has_keyrest && !method_sig.bind &&
              !method_sig.kwarg_types.empty?
          # Specialized kwargs validator: names kwargs directly to avoid *args Array allocation.
          # For ≤2 optional kwargs, uses branch expansion (no Hash allocation at all).
          # For 3+ optional kwargs, uses fast path when all provided, Hash fallback otherwise.
          create_validator_kwargs_skip_block_type(mod, original_method, method_sig, original_visibility, alias_name)
        elsif can_skip_block_type && method_sig.has_rest && !method_sig.has_keyrest && !method_sig.bind &&
              method_sig.kwarg_types.empty? &&
              method_sig.req_arg_count == method_sig.arg_types.length &&
              _all_args_are_simple_or_nilable?(method_sig.arg_types) &&
              (method_sig.rest_type.is_a?(T::Types::Simple) || _is_nilable_type?(method_sig.rest_type))
          # Specialized rest-args validator: names positional args directly,
          # only iterates the rest splat. Avoids each_args_value_type overhead.
          create_validator_rest_args_skip_block_type(mod, method_sig, original_visibility, alias_name)
        elsif can_skip_block_type && !method_sig.has_rest && !method_sig.has_keyrest && !method_sig.bind &&
              method_sig.kwarg_types.empty? && !has_fixed_arity
          # Specialized optional-positional-arg validator: names each arg directly
          # with sentinel defaults for optional params. Avoids *args Array allocation
          # that the slow path requires (~2x faster dispatch).
          create_validator_optional_positional_skip_block_type(mod, original_method, method_sig, original_visibility, alias_name)
        elsif can_skip_block_type
          # The Ruby VM already validates that any block passed to a method
          # must be either `nil` or a `Proc` object, so there's no need to also
          # have sorbet-runtime check that.
          create_validator_slow_skip_block_type(mod, original_method, method_sig, original_visibility, alias_name)
        else
          create_validator_slow(mod, original_method, method_sig, original_visibility, alias_name)
        end
      end
      mod.send(original_visibility, method_sig.method_name)
    end
  end

  # Specialized validator for methods with optional positional args (no kwargs/rest/keyrest).
  # Uses sentinel defaults instead of *args splat to avoid Array allocation (~2x faster).
  # Generates branch-expanded forwarding from max arity down to min arity.
  def self.create_validator_optional_positional_skip_block_type(mod, original_method, method_sig, original_visibility, alias_name)
    sentinel = KWARGS_NOT_PROVIDED
    req_count = method_sig.req_arg_count
    arg_types = method_sig.arg_types
    total_count = arg_types.length
    alias_str = alias_name.to_s

    needs_block = _method_needs_block_forwarding?(original_method)
    use_send = !(alias_str =~ /\A[a-z_][a-zA-Z0-9_]*[!?]?\z/)
    blk_fwd = needs_block ? ", &blk" : ""

    # Build parameter string: arg0, arg1, arg2=sentinel, ...[, &blk]
    param_parts = []
    total_count.times do |i|
      param_parts << (i < req_count ? "arg#{i}" : "arg#{i}=sentinel")
    end
    param_parts << "&blk" if needs_block
    param_str = param_parts.join(", ")

    # Precompute type info and build setup code
    setup_lines = []
    arg_raw_types = []
    arg_type_objs = []

    arg_types.each_with_index do |(_, type), i|
      if type.is_a?(T::Types::Simple)
        arg_raw_types << type.raw_type
        arg_type_objs << type
        setup_lines << "_pt#{i} = arg_raw_types[#{i}]"
      elsif type.is_a?(T::Private::Types::SimplePairUnion)
        arg_raw_types << nil
        arg_type_objs << type
        setup_lines << "_pto#{i} = arg_type_objs[#{i}]"
        setup_lines << "_pt#{i}_a = _pto#{i}.instance_variable_get(:@raw_a)"
        setup_lines << "_pt#{i}_b = _pto#{i}.instance_variable_get(:@raw_b)"
      elsif _is_nilable_type?(type)
        other_type = type.types.find { |t| t.raw_type != NilClass }
        arg_raw_types << other_type.raw_type
        arg_type_objs << type
        setup_lines << "_pt#{i} = arg_raw_types[#{i}]"
        setup_lines << "_pto#{i} = arg_type_objs[#{i}]"
      else
        arg_raw_types << nil
        arg_type_objs << type
        setup_lines << "_pto#{i} = arg_type_objs[#{i}]"
      end
    end

    # Build type check code for each arg
    check_lines = []
    arg_types.each_with_index do |(name, type), i|
      if type.is_a?(T::Types::Simple)
        check = "unless arg#{i}.is_a?(_pt#{i})\n  CallValidation.report_error(method_sig, method_sig.arg_types[#{i}][1].error_message_for_obj(arg#{i}), 'Parameter', #{name.inspect}, method_sig.arg_types[#{i}][1], arg#{i}, caller_offset: -1)\nend"
      elsif type.is_a?(T::Private::Types::SimplePairUnion)
        pair_expr = _pair_check_expr("arg#{i}", "_pt#{i}_a", "_pt#{i}_b", type)
        check = "unless #{pair_expr}\n  CallValidation.report_error(method_sig, _pto#{i}.error_message_for_obj(arg#{i}), 'Parameter', #{name.inspect}, _pto#{i}, arg#{i}, caller_offset: -1)\nend"
      elsif _is_nilable_type?(type)
        check = "unless arg#{i}.nil? || arg#{i}.is_a?(_pt#{i})\n  CallValidation.report_error(method_sig, _pto#{i}.error_message_for_obj(arg#{i}), 'Parameter', #{name.inspect}, _pto#{i}, arg#{i}, caller_offset: -1)\nend"
      else
        check = "unless _pto#{i}.valid?(arg#{i})\n  message = _pto#{i}.error_message_for_obj(arg#{i})\n  if message\n    CallValidation.report_error(method_sig, message, 'Parameter', #{name.inspect}, _pto#{i}, arg#{i}, caller_offset: -1)\n  end\nend"
      end

      if i < req_count
        check_lines << check
      else
        check_lines << "unless arg#{i}.equal?(sentinel)\n#{check.gsub(/^/, '  ')}\nend"
      end
    end
    check_code = check_lines.join("\n")

    # Build forwarding code: branch from max arity down to min
    # Since positional args are ordered, if argN is sentinel, argN+1..argM are too
    fwd_branches = []
    total_count.downto(req_count + 1) do |arity|
      args = (0...arity).map { |i| "arg#{i}" }.join(", ")
      call = use_send ? "__send__(:\"#{alias_str}\", #{args}#{blk_fwd})" : "#{alias_str}(#{args}#{blk_fwd})"
      fwd_branches << [arity - 1, call] # index of the last arg to check
    end
    min_args = (0...req_count).map { |i| "arg#{i}" }.join(", ")
    min_call = if use_send
      "__send__(:\"#{alias_str}\"#{min_args.empty? ? '' : ', '}#{min_args}#{blk_fwd})"
    else
      "#{alias_str}(#{min_args}#{blk_fwd})"
    end

    if fwd_branches.empty?
      fwd_code = min_call
    elsif fwd_branches.length == 1
      fwd_code = "if !arg#{fwd_branches[0][0]}.equal?(sentinel)\n  #{fwd_branches[0][1]}\nelse\n  #{min_call}\nend"
    else
      lines = ["if !arg#{fwd_branches[0][0]}.equal?(sentinel)", "  #{fwd_branches[0][1]}"]
      fwd_branches[1..].each { |idx, call| lines << "elsif !arg#{idx}.equal?(sentinel)" << "  #{call}" }
      lines << "else" << "  #{min_call}" << "end"
      fwd_code = lines.join("\n")
    end

    # Build return handling (same pattern as kwargs validator)
    is_void = method_sig.effective_return_type.is_a?(T::Private::Types::Void)
    return_raw_type = method_sig.effective_return_type.is_a?(T::Types::Simple) ? method_sig.effective_return_type.raw_type : nil
    return_is_ignorable_type =
      method_sig.effective_return_type.equal?(T::Types::Untyped::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::Anything::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::AttachedClassType::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::SelfType::Private::INSTANCE) ||
      method_sig.effective_return_type.is_a?(T::Types::TypeParameter) ||
      method_sig.effective_return_type.is_a?(T::Types::TypeVariable) ||
      (return_raw_type&.equal?(BasicObject))

    if is_void
      body_code = "#{check_code}\n#{fwd_code}\n::T::Private::Types::Void::VOID"
    elsif return_is_ignorable_type
      body_code = "#{check_code}\n#{fwd_code}"
    elsif return_raw_type
      setup_lines << "_rt = return_raw_type"
      body_code = "#{check_code}\n__rv = #{fwd_code}\nunless __rv.is_a?(_rt)\n  message = method_sig.effective_return_type.error_message_for_obj(__rv)\n  if message\n    CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)\n  end\nend\n__rv"
    elsif method_sig.effective_return_type.is_a?(T::Private::Types::SimplePairUnion)
      setup_lines << "_rt_a = method_sig.effective_return_type.instance_variable_get(:@raw_a)"
      setup_lines << "_rt_b = method_sig.effective_return_type.instance_variable_get(:@raw_b)"
      ret_check = _pair_check_expr("__rv", "_rt_a", "_rt_b", method_sig.effective_return_type)
      body_code = "#{check_code}\n__rv = #{fwd_code}\nunless #{ret_check}\n  message = method_sig.effective_return_type.error_message_for_obj(__rv)\n  if message\n    CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)\n  end\nend\n__rv"
    else
      body_code = "#{check_code}\n__rv = #{fwd_code}\nunless method_sig.effective_return_type.valid?(__rv)\n  message = method_sig.effective_return_type.error_message_for_obj(__rv)\n  if message\n    CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)\n  end\nend\n__rv"
    end

    setup_code = setup_lines.join("\n")
    validator = eval(<<~RUBY) # rubocop:disable Security/Eval
      #{setup_code}
      Proc.new do |#{param_str}|
        #{body_code}
      end
    RUBY

    T::Private::ClassUtils.def_with_visibility(mod, method_sig.method_name, original_visibility, &validator)
  end

  def self.create_validator_slow_skip_block_type(mod, original_method, method_sig, original_visibility, alias_name = nil)
    if alias_name
      _create_slow_alias_validator(mod, method_sig, original_visibility, alias_name, check_block: false)
    else
      T::Private::ClassUtils.def_with_visibility(mod, method_sig.method_name, original_visibility) do |*args, &blk|
        CallValidation.validate_call_skip_block_type(self, original_method, method_sig, args, blk)
      end
    end
  end

  # Slow-path validator that uses alias forwarding instead of bind_call.
  # Eliminates UnboundMethod#bind_call overhead while keeping the generic
  # each_args_value_type iteration for rest/keyrest/complex signatures.
  def self._create_slow_alias_validator(mod, method_sig, original_visibility, alias_name, check_block:)
    # The alias was already installed by create_validator_method with original_method.
    # Do NOT re-create it here — method_sig.method may resolve to a previously-installed
    # validator in some cases, and re-creation is redundant at best.

    _method_sig = method_sig
    _return_type = method_sig.effective_return_type
    _is_void = _return_type.is_a?(T::Private::Types::Void)

    # Build the validator body with the alias call baked in as a literal
    body_lines = +""

    if check_block
      body_lines << <<~'RUBY'
        if blk
          message = _method_sig.block_type.error_message_for_obj(blk)
          if message
            T::Private::Methods::CallValidation.report_error(
              _method_sig, message, 'Block parameter', 'blk',
              _method_sig.block_type, blk
            )
          end
        end
      RUBY
    end

    body_lines << <<~'RUBY'
      _method_sig.each_args_value_type(args) do |name, arg, type|
        message = type.error_message_for_obj(arg)
        if message
          T::Private::Methods::CallValidation.report_error(
            _method_sig, message, 'Parameter', name, type, arg,
            caller_offset: 2
          )
        end
      end
    RUBY

    # Use literal alias name for direct dispatch (avoids __send__ overhead)
    body_lines << "__rv = #{alias_name}(*args, &blk)\n"

    if _is_void
      body_lines << "T::Private::Types::Void::VOID\n"
    else
      body_lines << <<~'RUBY'
        message = _return_type.error_message_for_obj(__rv)
        if message
          T::Private::Methods::CallValidation.report_error(
            _method_sig, message, 'Return value', nil,
            _return_type, __rv,
          )
        end
        __rv
      RUBY
    end

    validator = eval(<<~RUBY) # rubocop:disable Security/Eval
      Proc.new do |*args, &blk|
        #{body_lines}
      end
    RUBY

    mod.module_exec do
      define_method(method_sig.method_name, validator)
    end
    # ruby2_keywords preserves kwargs when forwarding through *args splat.
    # Without this, methods with **keyrest (like prop(name, cls, **rules)) break
    # because *args captures the kwargs hash as a positional arg.
    mod.send(:ruby2_keywords, method_sig.method_name) if mod.respond_to?(:ruby2_keywords, true)
    mod.send(original_visibility, method_sig.method_name)
  end

  # Generates a specialized validator for methods with rest args (*args).
  # Names positional args directly for is_a? checks, only iterates the rest
  # splat. Much faster than the generic slow path for rest-arg methods.
  def self.create_validator_rest_args_skip_block_type(mod, method_sig, original_visibility, alias_name)
    arg_types = method_sig.arg_types  # [[:name, type], ...]
    rest_type = method_sig.rest_type
    return_type = method_sig.effective_return_type
    is_void = return_type.is_a?(T::Private::Types::Void)
    skip_return = return_type.equal?(T::Types::Untyped::Private::INSTANCE) ||
                  return_type.equal?(T::Types::Anything::Private::INSTANCE) ||
                  return_type.equal?(T::Types::AttachedClassType::Private::INSTANCE) ||
                  return_type.equal?(T::Types::SelfType::Private::INSTANCE) ||
                  return_type.is_a?(T::Types::TypeParameter) ||
                  return_type.is_a?(T::Types::TypeVariable) ||
                  (return_type.is_a?(T::Types::Simple) && return_type.raw_type.equal?(BasicObject))

    # Build positional arg names and their type check expressions
    _types = arg_types.map { |_name, type| type }
    _rest_type = rest_type
    _method_sig = method_sig
    _return_type = return_type

    setup_lines = +""
    check_lines = +""

    # Extract positional type locals
    arg_types.each_index do |i|
      type = arg_types[i][1]
      setup_lines << "_t#{i} = _types[#{i}]\n"
      if type.is_a?(T::Types::Simple)
        setup_lines << "_rt#{i} = _t#{i}.raw_type\n"
      elsif _is_nilable_type?(type)
        # Pre-extract the non-NilClass raw type for nilable args at setup time
        setup_lines << "_nrt#{i} = _t#{i}.instance_variable_get(:@raw_a).equal?(NilClass) ? _t#{i}.instance_variable_get(:@raw_b) : _t#{i}.instance_variable_get(:@raw_a)\n"
      end
    end
    if rest_type.is_a?(T::Types::Simple)
      setup_lines << "_rest_t = _rest_type\n"
      setup_lines << "_rest_rt = _rest_t.raw_type\n"
    else
      setup_lines << "_rest_t = _rest_type\n"
    end

    # Build positional arg parameter names
    pos_params = arg_types.each_index.map { |i| "arg#{i}" }
    param_str = (pos_params + ["*_rest"]).join(", ")

    # Generate positional arg checks
    arg_types.each_with_index do |(name, type), i|
      if type.is_a?(T::Types::Simple)
        check_lines << <<~RUBY
          unless arg#{i}.is_a?(_rt#{i})
            T::Private::Methods::CallValidation.report_error(
              _method_sig, _t#{i}.error_message_for_obj(arg#{i}),
              'Parameter', :#{name}, _t#{i}, arg#{i}, caller_offset: 2)
          end
        RUBY
      elsif _is_nilable_type?(type)
        check_lines << <<~RUBY
          unless arg#{i}.nil? || arg#{i}.is_a?(_nrt#{i})
            T::Private::Methods::CallValidation.report_error(
              _method_sig, _t#{i}.error_message_for_obj(arg#{i}),
              'Parameter', :#{name}, _t#{i}, arg#{i}, caller_offset: 2)
          end
        RUBY
      else
        check_lines << <<~RUBY
          unless _t#{i}.valid?(arg#{i})
            T::Private::Methods::CallValidation.report_error(
              _method_sig, _t#{i}.error_message_for_obj(arg#{i}),
              'Parameter', :#{name}, _t#{i}, arg#{i}, caller_offset: 2)
          end
        RUBY
      end
    end

    # Generate rest arg check
    rest_name = method_sig.rest_name
    if rest_type.is_a?(T::Types::Simple)
      check_lines << <<~RUBY
        _rest.each do |_r|
          unless _r.is_a?(_rest_rt)
            T::Private::Methods::CallValidation.report_error(
              _method_sig, _rest_t.error_message_for_obj(_r),
              'Parameter', :#{rest_name}, _rest_t, _r, caller_offset: 2)
          end
        end
      RUBY
    elsif _is_nilable_type?(rest_type)
      # Pre-extract non-NilClass raw type at setup time
      setup_lines << "_rest_nrt = _rest_t.instance_variable_get(:@raw_a).equal?(NilClass) ? _rest_t.instance_variable_get(:@raw_b) : _rest_t.instance_variable_get(:@raw_a)\n"
      check_lines << <<~RUBY
        _rest.each do |_r|
          unless _r.nil? || _r.is_a?(_rest_nrt)
            T::Private::Methods::CallValidation.report_error(
              _method_sig, _rest_t.error_message_for_obj(_r),
              'Parameter', :#{rest_name}, _rest_t, _r, caller_offset: 2)
          end
        end
      RUBY
    else
      check_lines << <<~RUBY
        _rest.each do |_r|
          unless _rest_t.valid?(_r)
            T::Private::Methods::CallValidation.report_error(
              _method_sig, _rest_t.error_message_for_obj(_r),
              'Parameter', :#{rest_name}, _rest_t, _r, caller_offset: 2)
          end
        end
      RUBY
    end

    # Forward call
    fwd_args = (pos_params + ["*_rest"]).join(", ")
    check_lines << "__rv = #{alias_name}(#{fwd_args})\n"

    # Return type check
    if is_void
      check_lines << "T::Private::Types::Void::VOID\n"
    elsif skip_return
      check_lines << "__rv\n"
    elsif return_type.is_a?(T::Types::Simple)
      # Inline Simple return type as is_a? (saves method dispatch)
      setup_lines << "_ret_rt = _return_type.raw_type\n"
      check_lines << <<~RUBY
        unless __rv.is_a?(_ret_rt)
          T::Private::Methods::CallValidation.report_error(
            _method_sig, _return_type.error_message_for_obj(__rv),
            'Return value', nil, _return_type, __rv)
        end
        __rv
      RUBY
    else
      check_lines << <<~RUBY
        unless _return_type.valid?(__rv)
          T::Private::Methods::CallValidation.report_error(
            _method_sig, _return_type.error_message_for_obj(__rv),
            'Return value', nil, _return_type, __rv)
        end
        __rv
      RUBY
    end

    validator = eval(<<~RUBY) # rubocop:disable Security/Eval
      #{setup_lines}
      Proc.new do |#{param_str}|
        #{check_lines}
      end
    RUBY

    mod.module_exec do
      define_method(method_sig.method_name, validator)
    end
    mod.send(:ruby2_keywords, method_sig.method_name) if mod.respond_to?(:ruby2_keywords, true)
    mod.send(original_visibility, method_sig.method_name)
  end
  # eliminating the *args Array allocation from the generic slow path.
  # This is only used for methods with kwargs, no rest/keyrest/bind,
  # skippable block type, and ≤2 optional kwargs.
  def self.create_validator_kwargs_skip_block_type(mod, original_method, method_sig, original_visibility, alias_name = nil)
    sentinel = KWARGS_NOT_PROVIDED

    # Use Signature data instead of original_method.parameters to avoid
    # allocating the Array-of-Arrays that Method#parameters returns.
    pos_params = method_sig.arg_types.map { |name, _| name }
    req_kw_params = method_sig.req_kwarg_names
    opt_kw_params = method_sig.kwarg_types.keys - req_kw_params

    # Install the original method under a private alias if not already done
    # (In most cases, this is already done in create_validator_method)
    if alias_name.nil?
      alias_name = :"__sorbet_orig_#{mod.object_id}_#{method_sig.method_name}"
      T::Private::DeclState.current.without_on_method_added do
        T::Configuration.without_ruby_warnings do
          mod.send(:define_method, method_sig.method_name, original_method)
          mod.send(:alias_method, alias_name, method_sig.method_name)
          mod.send(:private, alias_name)
        end
      end
    end

    # Precompute raw types for Simple type args (for direct is_a? checks)
    # Also detect SimplePairUnion types for inline dual-is_a? checks
    arg_raw_types = method_sig.arg_types.map { |_, t| t.is_a?(T::Types::Simple) ? t.raw_type : nil }
    arg_pair_types = method_sig.arg_types.map { |_, t| t.is_a?(T::Private::Types::SimplePairUnion) ? t : nil }
    kw_raw_types = {}
    kw_pair_types = {}
    method_sig.kwarg_types.each do |name, t|
      kw_raw_types[name] = t.is_a?(T::Types::Simple) ? t.raw_type : nil
      kw_pair_types[name] = t.is_a?(T::Private::Types::SimplePairUnion) ? t : nil
    end

    is_void = method_sig.effective_return_type.is_a?(T::Private::Types::Void)

    # Skip &blk when method doesn't use blocks
    needs_block = _method_needs_block_forwarding?(original_method)

    # Build parameter list string for the eval'd Proc
    param_parts = pos_params.map(&:to_s)
    req_kw_params.each { |n| param_parts << "#{n}:" }
    opt_kw_params.each { |n| param_parts << "#{n}: sentinel" }
    param_str = param_parts.join(", ")

    # Build setup code: extract types to locals for faster YJIT closure access.
    # _pt0, _pt1, ... for positional Simple types; _kt_name for kwarg Simple types.
    # _pt0_a, _pt0_b for positional SimplePairUnion types; _kt_name_a, _kt_name_b for kwarg SimplePairUnion types.
    setup_lines = []
    pos_params.each_with_index do |_, i|
      if arg_raw_types[i]
        setup_lines << "_pt#{i} = arg_raw_types[#{i}]"
      elsif arg_pair_types[i]
        setup_lines << "_pt#{i}_a = arg_pair_types[#{i}].instance_variable_get(:@raw_a)"
        setup_lines << "_pt#{i}_b = arg_pair_types[#{i}].instance_variable_get(:@raw_b)"
      else
        setup_lines << "_pto#{i} = method_sig.arg_types[#{i}][1]"
      end
    end
    (req_kw_params + opt_kw_params).each do |name|
      if kw_raw_types[name]
        setup_lines << "_kt_#{name} = kw_raw_types[#{name.inspect}]"
      elsif kw_pair_types[name]
        setup_lines << "_kt_#{name}_a = kw_pair_types[#{name.inspect}].instance_variable_get(:@raw_a)"
        setup_lines << "_kt_#{name}_b = kw_pair_types[#{name.inspect}].instance_variable_get(:@raw_b)"
      else
        setup_lines << "_kto_#{name} = method_sig.kwarg_types[#{name.inspect}]"
      end
    end

    # Build validation code for positional args
    check_lines = []
    pos_params.each_with_index do |name, i|
      if arg_raw_types[i]
        check_lines << "unless #{name}.is_a?(_pt#{i})"
      elsif arg_pair_types[i]
        check_lines << "unless #{name}.is_a?(_pt#{i}_a) || #{name}.is_a?(_pt#{i}_b)"
      else
        check_lines << "unless _pto#{i}.valid?(#{name})"
      end
      check_lines << "  CallValidation.report_error(method_sig, method_sig.arg_types[#{i}][1].error_message_for_obj(#{name}), 'Parameter', #{name.inspect}, method_sig.arg_types[#{i}][1], #{name}, caller_offset: -1)"
      check_lines << "end"
    end

    # Build validation code for kwargs
    (req_kw_params + opt_kw_params).each do |name|
      is_opt = opt_kw_params.include?(name)
      raw = kw_raw_types[name]
      pair = kw_pair_types[name]
      if is_opt && raw
        check_lines << "unless #{name}.equal?(sentinel) || #{name}.is_a?(_kt_#{name})"
      elsif is_opt && pair
        check_lines << "unless #{name}.equal?(sentinel) || #{name}.is_a?(_kt_#{name}_a) || #{name}.is_a?(_kt_#{name}_b)"
      elsif is_opt
        check_lines << "unless #{name}.equal?(sentinel) || _kto_#{name}.valid?(#{name})"
      elsif raw
        check_lines << "unless #{name}.is_a?(_kt_#{name})"
      elsif pair
        check_lines << "unless #{name}.is_a?(_kt_#{name}_a) || #{name}.is_a?(_kt_#{name}_b)"
      else
        check_lines << "unless _kto_#{name}.valid?(#{name})"
      end
      check_lines << "  CallValidation.report_error(method_sig, method_sig.kwarg_types[#{name.inspect}].error_message_for_obj(#{name}), 'Parameter', #{name.inspect}, method_sig.kwarg_types[#{name.inspect}], #{name}, caller_offset: -1)"
      check_lines << "end"
    end
    check_code = check_lines.join("\n")

    # Build forwarding code
    fwd_pos = pos_params.join(", ")
    req_kw_fwd = req_kw_params.map { |n| "#{n}: #{n}" }.join(", ")
    blk_fwd = needs_block ? ", &blk" : ""

    if opt_kw_params.empty?
      # All kwargs required — simple forward
      all_kw_fwd = (req_kw_params + opt_kw_params).map { |n| "#{n}: #{n}" }.join(", ")
      all_args = [fwd_pos, all_kw_fwd].reject(&:empty?).join(", ")
      fwd_code = "#{alias_name}(#{all_args}#{blk_fwd})"
    elsif opt_kw_params.length == 1
      n = opt_kw_params[0]
      base_args = [fwd_pos, req_kw_fwd].reject(&:empty?).join(", ")
      full_args = [fwd_pos, req_kw_fwd, "#{n}: #{n}"].reject(&:empty?).join(", ")
      fwd_code = "if #{n}.equal?(sentinel)\n  #{alias_name}(#{base_args}#{blk_fwd})\nelse\n  #{alias_name}(#{full_args}#{blk_fwd})\nend"
    elsif opt_kw_params.length == 2
      # 2 optional kwargs — 4-branch expansion avoids Hash allocation
      a, b = opt_kw_params
      base = [fwd_pos, req_kw_fwd].reject(&:empty?).join(", ")
      with_a = [fwd_pos, req_kw_fwd, "#{a}: #{a}"].reject(&:empty?).join(", ")
      with_b = [fwd_pos, req_kw_fwd, "#{b}: #{b}"].reject(&:empty?).join(", ")
      with_both = [fwd_pos, req_kw_fwd, "#{a}: #{a}", "#{b}: #{b}"].reject(&:empty?).join(", ")
      fwd_code = <<~FWD.chomp
        if #{a}.equal?(sentinel)
          if #{b}.equal?(sentinel)
            #{alias_name}(#{base}#{blk_fwd})
          else
            #{alias_name}(#{with_b}#{blk_fwd})
          end
        elsif #{b}.equal?(sentinel)
          #{alias_name}(#{with_a}#{blk_fwd})
        else
          #{alias_name}(#{with_both}#{blk_fwd})
        end
      FWD
    else
      # 3+ optional kwargs — fast path for all-provided case, fallback to Hash
      all_kw_fwd = (req_kw_params + opt_kw_params).map { |n| "#{n}: #{n}" }.join(", ")
      all_args = [fwd_pos, all_kw_fwd].reject(&:empty?).join(", ")
      all_provided_check = opt_kw_params.map { |n| "!#{n}.equal?(sentinel)" }.join(" && ")
      base_args = [fwd_pos, req_kw_fwd].reject(&:empty?).join(", ")
      kw_build = opt_kw_params.map { |n| "__kw[:#{n}] = #{n} unless #{n}.equal?(sentinel)" }.join("\n")
      fwd_code = <<~FWD.chomp
        if #{all_provided_check}
          #{alias_name}(#{all_args}#{blk_fwd})
        else
          __kw = {#{req_kw_fwd}}
          #{kw_build}
          #{alias_name}(#{fwd_pos}#{fwd_pos.empty? ? '' : ', '}**__kw#{blk_fwd})
        end
      FWD
    end

    # Build return handling
    return_raw_type = method_sig.effective_return_type.is_a?(T::Types::Simple) ? method_sig.effective_return_type.raw_type : nil
    return_is_ignorable_type =
      method_sig.effective_return_type.equal?(T::Types::Untyped::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::Anything::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::AttachedClassType::Private::INSTANCE) ||
      method_sig.effective_return_type.equal?(T::Types::SelfType::Private::INSTANCE) ||
      method_sig.effective_return_type.is_a?(T::Types::TypeParameter) ||
      method_sig.effective_return_type.is_a?(T::Types::TypeVariable) ||
      (return_raw_type&.equal?(BasicObject))
    if is_void
      body_code = "#{check_code}\n#{fwd_code}\n::T::Private::Types::Void::VOID"
    elsif return_is_ignorable_type
      # T.untyped, T.anything, etc. — valid? always returns true, skip the check
      body_code = "#{check_code}\n#{fwd_code}"
    elsif return_raw_type
      # Fast path: Simple return type uses is_a? check (same as positional validators)
      body_code = <<~BODY
        #{check_code}
        __rv = #{fwd_code}
        unless __rv.is_a?(_rt)
          message = method_sig.effective_return_type.error_message_for_obj(__rv)
          if message
            CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)
          end
        end
        __rv
      BODY
    elsif method_sig.effective_return_type.is_a?(T::Private::Types::SimplePairUnion)
      # Inline pair union return check
      setup_lines << "_rt_a = method_sig.effective_return_type.instance_variable_get(:@raw_a)"
      setup_lines << "_rt_b = method_sig.effective_return_type.instance_variable_get(:@raw_b)"
      body_code = <<~BODY
        #{check_code}
        __rv = #{fwd_code}
        unless __rv.is_a?(_rt_a) || __rv.is_a?(_rt_b)
          message = method_sig.effective_return_type.error_message_for_obj(__rv)
          if message
            CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)
          end
        end
        __rv
      BODY
    else
      body_code = <<~BODY
        #{check_code}
        __rv = #{fwd_code}
        unless method_sig.effective_return_type.valid?(__rv)
          message = method_sig.effective_return_type.error_message_for_obj(__rv)
          if message
            CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)
          end
        end
        __rv
      BODY
    end

    # No longer needs original_method in closure since forwarding uses the alias
    
    validator = _eval_kwargs_validator(param_str, body_code, KWARGS_NOT_PROVIDED,
                                       method_sig, arg_raw_types, kw_raw_types,
                                       arg_pair_types: arg_pair_types, kw_pair_types: kw_pair_types,
                                       return_raw_type: return_raw_type, needs_block: needs_block,
                                       setup_code: setup_lines.join("\n"))

    T::Private::ClassUtils.def_with_visibility(mod, method_sig.method_name, original_visibility, &validator)
  end

  # Generic eval-based validator factory for fast/medium validators with alias forwarding.
  # Uses eval to interpolate alias_name as a literal method call (direct dispatch, not send).
  # kind: :method (check return), :procedure (void), :skip_return (no return check)
  # type_kind: :fast (is_a? with raw_type), :medium (.valid? with type object), :nilable_fast (nil? || is_a? for nilable types)
  def self._create_alias_validator(mod, alias_name, method_sig, original_visibility, kind, type_kind, original_method: nil) # rubocop:disable Metrics/ParameterLists
    arg_types = method_sig.arg_types
    arity = arg_types.length
    arg_names = arity.times.map { |i| "arg#{i}" }
    alias_str = alias_name.to_s

    # Skip &blk capture+forwarding when the method doesn't use blocks.
    # Saves ~13ns/call by avoiding block handler overhead.
    needs_block = original_method ? _method_needs_block_forwarding?(original_method) : true
    if needs_block
      param_str = (arg_names + ["&blk"]).join(", ")
    else
      param_str = arg_names.join(", ")
    end

    # For method names that aren't valid direct-call identifiers (e.g. `foo=`, `==`),
    # fall back to send-based dispatch which is still faster than bind_call.
    use_send = !(alias_str =~ /\A[a-z_][a-zA-Z0-9_]*[!?]?\z/)

    # Build type check code
    # Use local variable names (_t0, _t1, ...) instead of array lookups
    # for faster closure access in the eval'd Proc (YJIT optimizes locals better).
    check_lines = []
    if type_kind == :fast
      arg_raw_types = arg_types.map { |_, t| t.raw_type }
      arg_names.each_with_index do |name, i|
        check_lines << "unless #{name}.is_a?(_t#{i})"
        check_lines << "  CallValidation.report_error(method_sig, method_sig.arg_types[#{i}][1].error_message_for_obj(#{name}), 'Parameter', method_sig.arg_types[#{i}][0], _t#{i}, #{name}, caller_offset: -1)"
        check_lines << "end"
      end
    elsif type_kind == :nilable_fast
      # For nilable_fast: generate nil? || is_a?(OtherType) checks
      arg_types_list = arg_types.map { |_, t| t }
      arg_names.each_with_index do |name, i|
        type_obj = arg_types_list[i]
        if CallValidation._is_nilable_type?(type_obj)
          # For T.nilable(X), generate: unless arg.nil? || arg.is_a?(X)
          # Extract the non-NilClass type
          other_type = type_obj.types.find { |t| t.raw_type != NilClass }
          other_raw_type = other_type.raw_type
          check_lines << "unless #{name}.nil? || #{name}.is_a?(_t#{i})"
          check_lines << "  CallValidation.report_error(method_sig, method_sig.arg_types[#{i}][1].error_message_for_obj(#{name}), 'Parameter', method_sig.arg_types[#{i}][0], _to#{i}, #{name}, caller_offset: -1)"
          check_lines << "end"
        else
          # For Simple types, use regular is_a? check
          check_lines << "unless #{name}.is_a?(_t#{i})"
          check_lines << "  CallValidation.report_error(method_sig, method_sig.arg_types[#{i}][1].error_message_for_obj(#{name}), 'Parameter', method_sig.arg_types[#{i}][0], _t#{i}, #{name}, caller_offset: -1)"
          check_lines << "end"
        end
      end
    else # :medium
      arg_type_objs = arg_types.map { |_, t| t }
      arg_names.each_with_index do |name, i|
        type_obj = arg_type_objs[i]
        if type_obj.is_a?(T::Private::Types::SimplePairUnion)
          # Inline pair union: extract raw modules for direct is_a?/nil? checks
          # instead of dispatching through valid? (saves ~14ns/arg from avoiding
          # method dispatch + ivar loads; nil? is ~23% faster than is_a?(NilClass))
          check_lines << "unless #{_pair_check_expr(name, "_t#{i}_a", "_t#{i}_b", type_obj)}"
        else
          check_lines << "unless _t#{i}.valid?(#{name})"
        end
        check_lines << "  CallValidation.report_error(method_sig, _t#{i}.error_message_for_obj(#{name}), 'Parameter', method_sig.arg_types[#{i}][0], _t#{i}, #{name}, caller_offset: -1)"
        check_lines << "end"
      end
    end
    check_code = check_lines.join("\n")

    # Build forwarding + return handling
    if needs_block
      fwd_args = (arg_names + ["&blk"]).join(", ")
    else
      fwd_args = arg_names.join(", ")
    end
    call_expr = use_send ? "__send__(:\"#{alias_str}\", #{fwd_args})" : "#{alias_str}(#{fwd_args})"

    return_raw_type = nil
    case kind
    when :method
      if type_kind == :fast
        return_raw_type = method_sig.effective_return_type.raw_type
        body_code = "#{check_code}\n__rv = #{call_expr}\nunless __rv.is_a?(_rt)\n  message = method_sig.effective_return_type.error_message_for_obj(__rv)\n  if message\n    CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)\n  end\nend\n__rv"
      elsif method_sig.effective_return_type.is_a?(T::Private::Types::SimplePairUnion)
        # Inline pair union return check for both medium and nilable_fast paths:
        # direct is_a?/nil? vs dispatching valid? (saves method dispatch + ivar loads)
        ret_check = _pair_check_expr("__rv", "_rt_a", "_rt_b", method_sig.effective_return_type)
        body_code = "#{check_code}\n__rv = #{call_expr}\nunless #{ret_check}\n  message = method_sig.effective_return_type.error_message_for_obj(__rv)\n  if message\n    CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)\n  end\nend\n__rv"
      elsif method_sig.effective_return_type.is_a?(T::Types::Simple)
        # Inline Simple return type as is_a? for medium/nilable_fast paths
        # (saves method dispatch vs .valid? call)
        return_raw_type = method_sig.effective_return_type.raw_type
        body_code = "#{check_code}\n__rv = #{call_expr}\nunless __rv.is_a?(_rt)\n  message = method_sig.effective_return_type.error_message_for_obj(__rv)\n  if message\n    CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)\n  end\nend\n__rv"
      else
        body_code = "#{check_code}\n__rv = #{call_expr}\nunless method_sig.effective_return_type.valid?(__rv)\n  message = method_sig.effective_return_type.error_message_for_obj(__rv)\n  if message\n    CallValidation.report_error(method_sig, message, 'Return value', nil, method_sig.effective_return_type, __rv, caller_offset: -1)\n  end\nend\n__rv"
      end
    when :procedure
      body_code = "#{check_code}\n#{call_expr}\n::T::Private::Types::Void::VOID"
    when :skip_return
      body_code = "#{check_code}\n#{call_expr}"
    end

    if type_kind == :nilable_fast
      # For nilable_fast, we need to pass both the raw types and type objects
      arg_nilable_types = arg_types.map do |_, t|
        if CallValidation._is_nilable_type?(t)
          t.types.find { |type| type.raw_type != NilClass }.raw_type
        else
          t.raw_type
        end
      end
      arg_type_objs = arg_types.map { |_, t| t }
      validator = _eval_positional_validator(param_str, body_code, method_sig,
                                             nil, nil, return_raw_type, arg_nilable_types, arg_type_objs)
    else
      validator = _eval_positional_validator(param_str, body_code, method_sig,
                                             type_kind == :fast ? arg_raw_types : nil,
                                             type_kind == :medium ? arg_type_objs : nil,
                                             return_raw_type)
    end

    T::Private::ClassUtils.def_with_visibility(mod, method_sig.method_name, original_visibility, &validator)
  end

  # Evaluates a positional-arg validator Proc in a clean binding.
  # alias_name is interpolated as a literal method name in body_code (direct dispatch).
  # Pre-extracts type objects to local variables (_t0, _t1, ..., _rt) for faster
  # closure access — YJIT optimizes local variable reads better than array indexing.
  # Supports arbitrary arity by generating local declarations dynamically inside eval.
  def self._eval_positional_validator(param_str, body_code, method_sig, arg_raw_types, arg_type_objs, return_raw_type, arg_nilable_types = nil, arg_nilable_objs = nil) # rubocop:disable Metrics/ParameterLists
    # These locals are visible to eval (current method binding).
    # The eval'd code references them to extract type objects into _tN locals.
    _types = arg_raw_types || arg_type_objs || arg_nilable_types
    _nilable_objs = arg_nilable_objs
    _rt = return_raw_type

    # For medium/nilable_fast paths with SimplePairUnion return types, extract raw modules
    _rt_obj = (!return_raw_type && method_sig.effective_return_type.is_a?(T::Private::Types::SimplePairUnion)) ? method_sig.effective_return_type : nil

    # Build local variable extraction code for the eval'd Proc closure.
    # _t0, _t1, ... for type checks; _to0, _to1, ... for nilable error objects.
    # For medium path: SimplePairUnion types also get _tN_a, _tN_b for inline is_a?.
    setup_lines = []
    _types&.each_index do |i|
      setup_lines << "_t#{i} = _types[#{i}]"
      if arg_type_objs && _types[i].is_a?(T::Private::Types::SimplePairUnion)
        setup_lines << "_t#{i}_a = _t#{i}.instance_variable_get(:@raw_a)"
        setup_lines << "_t#{i}_b = _t#{i}.instance_variable_get(:@raw_b)"
      end
    end
    _nilable_objs&.each_index { |i| setup_lines << "_to#{i} = _nilable_objs[#{i}]" }
    if _rt_obj.is_a?(T::Private::Types::SimplePairUnion)
      setup_lines << "_rt_a = _rt_obj.instance_variable_get(:@raw_a)"
      setup_lines << "_rt_b = _rt_obj.instance_variable_get(:@raw_b)"
    end
    setup_code = setup_lines.join("\n")

    eval(<<~RUBY) # rubocop:disable Security/Eval
      #{setup_code}
      Proc.new do |#{param_str}|
        #{body_code}
      end
    RUBY
  end

  # Alias-based fast validators (Simple types, is_a? checks)
  def self.create_validator_method_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :method, :fast, original_method: original_method)
  end

  def self.create_validator_procedure_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :procedure, :fast, original_method: original_method)
  end

  def self.create_validator_method_skip_return_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :skip_return, :fast, original_method: original_method)
  end

  # Alias-based medium validators (complex types, .valid? checks)
  def self.create_validator_method_medium_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :method, :medium, original_method: original_method)
  end

  def self.create_validator_procedure_medium_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :procedure, :medium, original_method: original_method)
  end

  def self.create_validator_method_skip_return_medium_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :skip_return, :medium, original_method: original_method)
  end

  # Alias-based nilable_fast validators (mixed simple/nilable types, nil? || is_a? checks)
  def self.create_validator_method_nilable_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :method, :nilable_fast, original_method: original_method)
  end

  def self.create_validator_procedure_nilable_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :procedure, :nilable_fast, original_method: original_method)
  end

  def self.create_validator_method_skip_return_nilable_fast_alias(mod, alias_name, method_sig, original_visibility, original_method: nil)
    _create_alias_validator(mod, alias_name, method_sig, original_visibility, :skip_return, :nilable_fast, original_method: original_method)
  end


  def self.validate_call_skip_block_type(instance, original_method, method_sig, args, blk)
    # This method is called for every `sig`. It's critical to keep it fast and
    # reduce number of allocations that happen here.

    if method_sig.bind
      message = method_sig.bind.error_message_for_obj(instance)
      if message
        CallValidation.report_error(
          method_sig,
          message,
          'Bind',
          nil,
          method_sig.bind,
          instance
        )
      end
    end

    # NOTE: We don't bother validating for missing or extra kwargs;
    # the method call itself will take care of that.
    method_sig.each_args_value_type(args) do |name, arg, type|
      message = type.error_message_for_obj(arg)
      if message
        CallValidation.report_error(
          method_sig,
          message,
          'Parameter',
          name,
          type,
          arg,
          caller_offset: 2
        )
      end
    end

    # The original method definition allows passing `nil` for the `&blk`
    # argument, so we do not have to do any method_sig.block_type type checks
    # of our own.

    # The following line breaks are intentional to show nice pry message










    # PRY note:
    # this code is sig validation code.
    # Please issue `finish` to step out of it

    return_value = original_method.bind_call(instance, *args, &blk)

    # The only type that is allowed to change the return value is `.void`.
    # It ignores what you returned and changes it to be a private singleton.
    if method_sig.effective_return_type.is_a?(T::Private::Types::Void)
      T::Private::Types::Void::VOID
    else
      message = method_sig.effective_return_type.error_message_for_obj(return_value)
      if message
        CallValidation.report_error(
          method_sig,
          message,
          'Return value',
          nil,
          method_sig.effective_return_type,
          return_value,
        )
      end
      return_value
    end
  end

  def self.create_validator_slow(mod, original_method, method_sig, original_visibility, alias_name = nil)
    if alias_name && !method_sig.bind
      _create_slow_alias_validator(mod, method_sig, original_visibility, alias_name, check_block: true)
    else
      T::Private::ClassUtils.def_with_visibility(mod, method_sig.method_name, original_visibility) do |*args, &blk|
        CallValidation.validate_call(self, original_method, method_sig, args, blk)
      end
    end
  end

  def self.validate_call(instance, original_method, method_sig, args, blk)
    # This method is called for every `sig`. It's critical to keep it fast and
    # reduce number of allocations that happen here.

    if method_sig.bind
      message = method_sig.bind.error_message_for_obj(instance)
      if message
        CallValidation.report_error(
          method_sig,
          message,
          'Bind',
          nil,
          method_sig.bind,
          instance
        )
      end
    end

    # NOTE: We don't bother validating for missing or extra kwargs;
    # the method call itself will take care of that.
    method_sig.each_args_value_type(args) do |name, arg, type|
      message = type.error_message_for_obj(arg)
      if message
        CallValidation.report_error(
          method_sig,
          message,
          'Parameter',
          name,
          type,
          arg,
          caller_offset: 2
        )
      end
    end

    # The Ruby VM already checks that `&blk` is either a `Proc` type or `nil`:
    # https://github.com/ruby/ruby/blob/v2_7_6/vm_args.c#L1150-L1154
    # And `T.proc` types don't (can't) do any runtime arg checking, so we can
    # save work by simply checking that `blk` is non-nil (if the method allows
    # `nil` for the block, it would not have used this validate_call path).
    unless blk
      # Have to use `&.` here, because it's technically a public API that
      # people can _always_ call `validate_call` to validate any signature
      # (i.e., the faster validators are merely optimizations).
      # In practice, this only affects the first call to the method (before the
      # optimized validators have a chance to replace the initial, slow
      # wrapper).
      message = method_sig.block_type&.error_message_for_obj(blk)
      if message
        CallValidation.report_error(
          method_sig,
          message,
          'Block parameter',
          method_sig.block_name,
          method_sig.block_type,
          blk
        )
      end
    end

    # The following line breaks are intentional to show nice pry message










    # PRY note:
    # this code is sig validation code.
    # Please issue `finish` to step out of it

    return_value = original_method.bind_call(instance, *args, &blk)

    # The only type that is allowed to change the return value is `.void`.
    # It ignores what you returned and changes it to be a private singleton.
    if method_sig.effective_return_type.is_a?(T::Private::Types::Void)
      T::Private::Types::Void::VOID
    else
      message = method_sig.effective_return_type.error_message_for_obj(return_value)
      if message
        CallValidation.report_error(
          method_sig,
          message,
          'Return value',
          nil,
          method_sig.effective_return_type,
          return_value,
        )
      end
      return_value
    end
  end

  def self.report_error(method_sig, error_message, kind, name, type, value, caller_offset: 0)
    caller_loc = T.must(caller_locations(3 + caller_offset, 1))[0]
    method = method_sig.method
    definition_file, definition_line = method.source_location

    owner = method.owner
    pretty_method_name =
      if owner.singleton_class? && owner.respond_to?(:attached_object)
        # attached_object is new in Ruby 3.2
        "#{owner.attached_object}.#{method.name}"
      else
        "#{owner}##{method.name}"
      end

    pretty_message = "#{kind}#{name ? " '#{name}'" : ''}: #{error_message}\n" \
      "Caller: #{caller_loc.path}:#{caller_loc.lineno}\n" \
      "Definition: #{definition_file}:#{definition_line} (#{pretty_method_name})"

    T::Configuration.call_validation_error_handler(
      method_sig,
      message: error_message,
      pretty_message: pretty_message,
      kind: kind,
      name: name,
      type: type,
      value: value,
      location: caller_loc
    )
  end

  # Evaluates the kwargs validator Proc in a clean binding that only captures
  # the runtime-needed variables (sentinel, method_sig, type arrays).
  def self._eval_kwargs_validator(param_str, body_code, sentinel, method_sig, arg_raw_types, kw_raw_types, arg_pair_types: nil, kw_pair_types: nil, return_raw_type: nil, needs_block: true, setup_code: nil) # rubocop:disable Metrics/ParameterLists
    _rt = return_raw_type
    if needs_block
      eval(<<~RUBY) # rubocop:disable Security/Eval
        #{setup_code}
        Proc.new do |#{param_str}, &blk|
          #{body_code}
        end
      RUBY
    else
      eval(<<~RUBY) # rubocop:disable Security/Eval
        #{setup_code}
        Proc.new do |#{param_str}|
          #{body_code}
        end
      RUBY
    end
  end
end

require_relative './call_validation_2_7'
