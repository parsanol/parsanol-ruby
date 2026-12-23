# frozen_string_literal: true

module Parsanol
  # Ractor-isolation support: the sharing half of the Context law
  # (`shareable_value` / `shareable_proc`) plus the legacy key-based
  # facade over the running Ractor's Context (Parsanol::Context).
  #
  # Ruby Ractors forbid sharing a mutable object through a constant,
  # accessing class variables, and setting a class/module instance
  # variable from a non-main Ractor. GLOBAL READ-ONLY content is built
  # at load, frozen and shared; CONTEXT information (the lazy memos:
  # grammar caches, symbol caches, availability flags, VM program
  # caches) lives in `Context.current` — one Context per Ractor,
  # never shared.
  module RactorSupport
    # Key for the per-Ractor bag in Thread.current[]. (Legacy:
    # `Context` owns the mutable state now.)
    STORE_KEY = :parsanol_ractor_local

    module_function

    # True when running in the main Ractor (also true when the runtime
    # has no Ractor, e.g. older Rubies or non-GVL engines).
    def main_ractor?
      return true unless defined?(::Ractor)
      # Ractor.main? exists only on Ruby 3.4+; older Rubies compare
      # against the main Ractor object.
      return ::Ractor.main? if ::Ractor.respond_to?(:main?)

      ::Ractor.current.equal?(::Ractor.main)
    end

    # Deep-freeze +value+ and mark it shareable for non-main Ractors.
    def shareable_value(value)
      return value unless defined?(::Ractor)

      ::Ractor.make_shareable(value)
    end

    # Like shareable_value, but a value that cannot be made shareable
    # (a Proc closing over unshareable state, an object with a self-bound
    # Proc) stays as it is — usable on the main Ractor only. Sharing is
    # opt-in per value: only when explicitly useful AND safe.
    def maybe_shareable(value)
      shareable_value(value)
    rescue StandardError
      value
    end

    # Make +block+ shareable so a method defined from it can be called
    # from non-main Ractors. Falls back to +block+ when the block itself
    # references unshareable state (or there is no Ractor).
    def shareable_proc(block)
      return block unless defined?(::Ractor)

      ::Ractor.make_shareable(block)
    rescue StandardError
      block
    end

    # Define a method whose defining Proc is shareable.
    def define_shareable_method(target, name, &block)
      target.define_method(name, shareable_proc(block))
    end

    # The per-Ractor key/value store.
    def store
      Thread.current[STORE_KEY] ||= {}
    end

    # The value stored under +key+, computing and storing it with the
    # block on first access. Backed by the running Ractor's Context
    # (`Context.current.bag`); named Context accessors are the
    # preferred form for new code.
    def fetch(key, &)
      Context.current.bag(key, &)
    end
  end
end
