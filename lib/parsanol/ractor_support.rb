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

    # Default gems the parse path reaches from a worker: +Digest::MD5+
    # (the structure hash behind every grammar handle and VM program
    # key), +StringScanner+ (Source), +JSON+ (grammar serialization and
    # the batch decoder) and +Set+ (FirstSet, the skip injector). Each
    # is a RubyGems-managed feature, and a worker cannot +require+
    # through RubyGems (IsolationError) nor autoload (UnsafeError on
    # Ruby < 3.4), so they are loaded here on the main Ractor.
    PREWARM_FEATURES = %w[set json strscan digest/md5].freeze

    # Prepare the library for non-main Ractors: resolve every autoload
    # under {Parsanol} recursively, load the default gems above and
    # settle the native extension — all on the MAIN Ractor, before any
    # worker starts (ruby#727: a cold worker on Ruby < 3.4 died on
    # `Parsanol::Source`'s autoload; ruby#729: a cold worker on any Ruby
    # skipped the compiled-VM fast path because the VM was unloaded).
    #
    # @return [Boolean] true when the preparation ran
    def prepare_ractors! # rubocop:disable Naming/PredicateMethod -- returns the Boolean outcome of a command
      return false unless main_ractor?

      PREWARM_FEATURES.each do |feature|
        require feature
      rescue LoadError
        nil # an optional feature (e.g. no json on a slim runtime)
      end
      unresolved = resolve_autoloads
      unless unresolved.empty?
        warn "parsanol: prepare_ractors! could not resolve " \
             "#{unresolved.join(', ')} — a worker that reaches it must " \
             "be given an already-loaded constant"
      end
      # The extension loads from the main Ractor only (RubyGems'
      # activation monitor is unshareable); a worker then finds
      # `Native.is_available` already defined and never requires.
      Parsanol::Native.available?
      true
    end

    # Resolve +mod+'s autoloads recursively, on the main Ractor.
    # Returns the constants that could not be resolved (an optional
    # dependency the runtime does not have) — the caller reports them
    # instead of failing the whole preparation.
    def resolve_autoloads(mod = Parsanol, seen = {}.compare_by_identity,
                          unresolved = [])
      return unresolved if seen[mod]

      seen[mod] = true
      mod.constants(false).each do |name|
        value = begin
          mod.const_get(name)
        rescue StandardError, LoadError
          unresolved << "#{mod}::#{name}"
          next
        end
        resolve_autoloads(value, seen, unresolved) if value.is_a?(Module)
      end
      unresolved
    end
  end
end
