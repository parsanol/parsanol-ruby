# frozen_string_literal: true

module Parsanol
  # Ractor-isolation support for the library's process-level caches.
  #
  # Ruby Ractors forbid sharing a mutable object through a constant,
  # accessing class variables, and setting a class/module instance
  # variable from a non-main Ractor. The library's lazy memos (grammar
  # caches, symbol caches, availability flags, VM program caches) live
  # in per-Ractor storage instead: Thread.current[] is isolated per
  # Ractor (and per Fiber), so every Ractor gets a private copy and no
  # mutable state crosses a Ractor boundary.
  module RactorSupport
    # Key for the per-Ractor bag in Thread.current[].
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
    # block on first access. The block result must live in this Ractor
    # (no Ractor-shareable requirement on values computed and read
    # there).
    def fetch(key)
      s = store
      return s[key] if s.key?(key)

      s[key] = yield
    end
  end
end
