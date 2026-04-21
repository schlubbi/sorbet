# frozen_string_literal: true
# typed: false

module T::Private
  module Casts
    def self.cast(value, type, cast_method)
      # Fast path: plain Module type (Integer, String, etc.) where value matches.
      # Using `Module === type` instead of `type.is_a?(Module)` keeps the receiver
      # monomorphic (always Module), avoiding YJIT megamorphic fallbacks when
      # this call site alternates between Class and T::Types::Base receivers.
      return value if Module === type && value.is_a?(type)

      # Fast path: nil value with a nilable SimplePairUnion (e.g. T.nilable(Integer)).
      # nil? is a YJIT-optimized pointer compare (~1ns); skips valid? dispatch entirely.
      # For non-nil values, nil? is false and this line costs ~1ns.
      return value if value.nil? && T::Private::Types::SimplePairUnion === type && type.nil_valid?

      # Fast path: already-resolved T::Types::Base (e.g. T.nilable(X), unions).
      # Skips coerce_and_check_module_types (identity for Base) and
      # error_message_for_obj (which re-calls valid? internally).
      return value if T::Types::Base === type && type.valid?(value)

      begin
        coerced_type = T::Utils::Private.coerce_and_check_module_types(type, value, true)
        return value unless coerced_type

        error = coerced_type.error_message_for_obj(value)
        return value unless error

        caller_loc = T.must(caller_locations(2..2)).first

        suffix = "Caller: #{T.must(caller_loc).path}:#{T.must(caller_loc).lineno}"

        raise TypeError.new("#{cast_method}: #{error}\n#{suffix}")
      rescue TypeError => e # raise into rescue to ensure e.backtrace is populated
        T::Configuration.inline_type_error_handler(e, {kind: cast_method, value: value, type: type})
        value
      end
    end

    # there's a lot of shared logic with the above one, but factoring
    # it out like this makes it easier to hopefully one day delete
    # this one
    def self.cast_recursive(value, type, cast_method)
      begin
        error = T::Utils.coerce(type).error_message_for_obj_recursive(value)
        return value unless error

        caller_loc = T.must(caller_locations(2..2)).first

        suffix = "Caller: #{T.must(caller_loc).path}:#{T.must(caller_loc).lineno}"

        raise TypeError.new("#{cast_method}: #{error}\n#{suffix}")
      rescue TypeError => e # raise into rescue to ensure e.backtrace is populated
        T::Configuration.inline_type_error_handler(e, {kind: cast_method, value: value, type: type})
        value
      end
    end
  end
end
