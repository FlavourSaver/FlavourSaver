require "flavour_saver/runtime"

module FlavourSaver
  # Decides whether a template may call +name+ on the object that will really
  # receive the call.
  #
  # FlavourSaver wraps each object in a Decorator, and passes calls the
  # Decorator doesn't define on to the object inside.
  # Runtime#forbidden_method? checks only the Decorator. This module checks
  # the object inside.
  #
  # That matters because a template can call methods on whatever an earlier call
  # returned, so it can reach far beyond the original context.
  #
  # Only calls written in templates are checked. Helpers are trusted Ruby code
  # and can call anything.
  #
  # The rules, in order:
  #
  # 1. Some objects are tools, not data: modules, classes, IO, procs, bindings,
  #    threads, ENV. Templates can't call anything on them. Their dangerous
  #    methods are ordinary public ones, so we can't pick out just those.
  # 2. Core types (String, Array, Hash, numbers...) only answer to a fixed list
  #    of methods. We can't go by where a method is defined, because
  #    ActiveSupport adds constantize directly to String, next to upcase.
  # 3. Any other object is the application's own. Its methods are callable
  #    unless they are part of the surface every object inherits, or one of
  #    Enumerable's methods that isn't on the list (Enumerable#inject takes a
  #    method name and calls it).
  #
  # Methods on the rule 2 lists must only return other core values. That way a
  # template that starts with plain data can't use them to reach anything else.
  # The specs check this for methods that can be called without arguments;
  # check the others by hand when adding to a list.
  module Dispatch
    ENUMERABLE_METHODS = %i[
      count first min max sort sum to_a entries take drop uniq tally minmax
      to_set
    ].freeze

    STRING_METHODS = %i[
      [] to_s to_str to_i to_f to_sym length size bytesize upcase downcase
      capitalize swapcase strip lstrip rstrip chomp chop chars lines reverse
      squeeze split slice
      first last truncate truncate_words squish titleize titlecase humanize
      parameterize underscore dasherize camelize camelcase pluralize
      singularize upcase_first downcase_first presence
    ].freeze

    SYMBOL_METHODS = %i[
      to_s to_sym length size upcase downcase capitalize presence
    ].freeze

    NUMERIC_METHODS = %i[
      to_s to_i to_int to_f to_r abs magnitude round floor ceil truncate succ
      pred next numerator denominator ordinalize ordinal presence
    ].freeze

    NIL_METHODS = %i[to_s to_a to_i to_f to_h presence].freeze
    BOOLEAN_METHODS = %i[to_s presence].freeze

    ARRAY_METHODS = (ENUMERABLE_METHODS + %i[
      [] at dig fetch slice values_at index length size last compact flatten
      reverse rotate join sample shuffle to_ary
      second third fourth fifth to_sentence presence
    ]).freeze

    HASH_METHODS = (ENUMERABLE_METHODS + %i[
      [] dig fetch key keys values values_at length size to_h invert compact
      stringify_keys symbolize_keys with_indifferent_access presence
    ]).freeze

    RANGE_METHODS = (ENUMERABLE_METHODS + %i[
      begin end last size to_s presence
    ]).freeze

    ENUMERATOR_METHODS = (ENUMERABLE_METHODS + %i[size]).freeze

    TIME_METHODS = %i[
      to_s to_i to_f to_r to_a year month mon day mday hour min sec usec nsec
      wday yday zone utc_offset getutc getgm getlocal strftime iso8601
      xmlschema httpdate rfc2822 to_date to_time to_fs to_formatted_s presence
    ].freeze

    DATE_METHODS = %i[
      to_s year month mon day mday wday yday cwday cweek cwyear jd next_day
      prev_day next_month prev_month next_year prev_year strftime iso8601
      xmlschema httpdate rfc2822 rfc3339 to_date to_time to_fs to_formatted_s
      presence
    ].freeze

    # Ordered: the first entry whose class matches the receiver wins, so a
    # subclass must come before its parent. Keyed by name so that classes
    # which may not be loaded (Date) are simply skipped until they are.
    CORE_TYPES = {
      "ActiveSupport::SafeBuffer" => STRING_METHODS,
      "ActiveSupport::HashWithIndifferentAccess" => HASH_METHODS,
      "String" => STRING_METHODS,
      "Symbol" => SYMBOL_METHODS,
      "Integer" => NUMERIC_METHODS,
      "Float" => NUMERIC_METHODS,
      "Rational" => NUMERIC_METHODS,
      "Complex" => NUMERIC_METHODS,
      "Numeric" => NUMERIC_METHODS,
      "NilClass" => NIL_METHODS,
      "TrueClass" => BOOLEAN_METHODS,
      "FalseClass" => BOOLEAN_METHODS,
      "Array" => ARRAY_METHODS,
      "Hash" => HASH_METHODS,
      "Range" => RANGE_METHODS,
      "Enumerator" => ENUMERATOR_METHODS,
      "Time" => TIME_METHODS,
      "DateTime" => DATE_METHODS,
      "Date" => DATE_METHODS
    }.freeze

    # Objects that do things (read files, run code) rather than hold data. Listed
    # by name because some may not be loaded.
    NEVER_DATA = %w[
      Module IO Dir Proc Method UnboundMethod Binding Thread ThreadGroup Fiber
      Ractor TracePoint StringIO Pathname Tempfile
      RubyVM::InstructionSequence ObjectSpace::WeakMap
    ].freeze

    COMPARABLE_METHODS = %i[clamp].freeze

    MAX_DELEGATION_DEPTH = 8
    DELEGATOR_INTERNALS = %i[__getobj__ __setobj__].freeze

    # Taken from Kernel so we always use Ruby's own version, even if the object
    # being checked overrides public_method.
    PUBLIC_METHOD = ::Kernel.instance_method(:public_method)
    private_constant :PUBLIC_METHOD

    @extra_methods = {}.freeze
    @resolved = {}

    module_function

    # Raises ForbiddenMethodException unless +name+ may be called on
    # +receiver+ from a template.
    def check!(receiver, name)
      return if allowed?(receiver, name)

      raise ForbiddenMethodException, "Refusing to call #{name.to_sym.inspect} on #{describe(receiver)} from a template. Templates can call the methods your own objects define, and a fixed list of methods on core types such as String, Array and Hash. Register a helper to expose anything else, or see FlavourSaver.allow_methods."
    end

    # The runtime iterates values itself, without dispatching #each. Raises
    # ForbiddenMethodException if +value+ isn't data.
    def check_iterable!(value)
      target = value
      depth = 0
      while delegator?(target) && !never_data?(target) && depth < MAX_DELEGATION_DEPTH
        target = target.__getobj__
        depth += 1
      end
      # Still a delegator means we hit the depth limit without finding out what
      # is inside, so refuse.
      return unless never_data?(target) || delegator?(target)

      raise ForbiddenMethodException, "Refusing to iterate over #{describe(target)} from a template. Expose its contents as an array through a helper or a method on your context."
    end

    def allowed?(receiver, name, depth = 0)
      name = name.to_sym
      return false if never_data?(receiver)

      if delegator?(receiver)
        return delegated_allowed?(receiver, name, depth)
      end

      method = public_method_of(receiver, name)
      owner = method&.owner
      core_class, methods = core_type_of(receiver)

      if core_class
        # A subclass of a core type that isn't listed above (a Hashie::Mash, an
        # application's own String) is the application's own object as far as
        # the methods it adds are concerned. Everything it inherits is held to
        # the list.
        return true if owner.nil?
        unless core_class <= owner
          return true unless alias_of?(method, core_class)
          name = method.original_name
        end
        return methods.include?(name) || extra_method?(receiver, name)
      end

      # The receiver answers respond_to? but defines no such method: it is
      # driven by method_missing, which its class wrote on purpose.
      return true if owner.nil?
      return false if owner >= ::Object || alias_of?(method, ::Object)
      return ENUMERABLE_METHODS.include?(name) if owner.equal?(::Enumerable)
      return COMPARABLE_METHODS.include?(name) if owner.equal?(::Comparable)
      return ENUMERABLE_METHODS.include?(method.original_name) if alias_of?(method, ::Enumerable)

      true
    end

    # Adds +names+ to the methods templates may call on instances of the core
    # type +klass+ (String, Array, Hash, Integer, Time...).
    #
    #   FlavourSaver.allow_methods(String, :center, :ljust)
    #
    # Only allow methods that return plain data. If one returns a class, file or
    # proc, templates still can't call anything on that result. But don't allow
    # methods that take a method name and call it, like inject or public_send:
    # nothing here can detect those.
    def allow_methods(klass, *names)
      raise ArgumentError, "expected a class or module, got #{klass.inspect}" unless ::Module === klass
      unless CORE_TYPES.any? { |const_name, _| (core = resolve(const_name)) && klass <= core }
        raise ArgumentError, "#{klass} isn't a core type. Templates can already call the methods your own classes define; register a helper to expose one inherited from Object."
      end

      updated = @extra_methods.dup
      updated[klass] = ((updated[klass] || []) + names.map(&:to_sym)).uniq.freeze
      @extra_methods = updated.freeze
      nil
    end

    def reset_allowed_methods
      @extra_methods = {}.freeze
    end

    def never_data?(receiver)
      return true if ::ENV.equal?(receiver)

      NEVER_DATA.any? { |const_name| (klass = resolve(const_name)) && klass === receiver }
    end

    def core_type_of(receiver)
      CORE_TYPES.each do |const_name, methods|
        klass = resolve(const_name)
        return [klass, methods] if klass && klass === receiver
      end
      nil
    end

    def extra_method?(receiver, name)
      @extra_methods.any? { |klass, names| klass === receiver && names.include?(name) }
    end

    def delegator?(receiver)
      defined?(::Delegator) && ::Delegator === receiver
    end

    # A Delegator passes calls through to the object it wraps. A wrapped String
    # isn't a String to our type checks, so without this it would skip the
    # String allowlist.
    #
    # Methods the application wrote on the delegator itself are allowed. Calls
    # it passes through are checked against the wrapped object instead.
    def delegated_allowed?(receiver, name, depth)
      return false if depth >= MAX_DELEGATION_DEPTH
      return false if DELEGATOR_INTERNALS.include?(name)

      method = begin
        (class << receiver; self; end).public_instance_method(name)
      rescue ::NameError
        nil
      end

      if method && !generated_by_delegate?(method)
        !(method.owner >= ::Delegator || alias_of?(method, ::Delegator) || alias_of?(method, ::Object))
      else
        # An alias of a generated method forwards under the original name.
        name = method.original_name if method
        return false if DELEGATOR_INTERNALS.include?(name)

        allowed?(receiver.__getobj__, name, depth + 1)
      end
    end

    # DelegateClass(X) creates a class with a pass-through method for each of X's
    # public methods. They look like methods the application wrote, so we tell
    # them apart by source file: generated ones come from Ruby's delegate.rb.
    def generated_by_delegate?(method)
      file = method.source_location&.first
      !file.nil? && file == ::Delegator.instance_method(:__getobj__).source_location&.first
    end

    # Whether +method+ is another name for a method +mod+ already has. An alias
    # is owned by the class that made it, so OpenStruct#send! looks like
    # OpenStruct's own method when it is really Object#send.
    #
    # The source locations are compared because a class can define its own
    # version of a method and alias that, which is fine. Methods written in C
    # have no location, so two of those count as the same.
    def alias_of?(method, mod)
      original = method.original_name
      return false if original == method.name

      mod.instance_method(original).source_location == method.source_location
    rescue ::NameError
      false
    end

    # The public method +name+ on +receiver+, or nil if there isn't one (it is
    # handled by method_missing). Private methods don't count: public_send
    # skips them, so a method_missing object with a field called "format" must
    # not be judged by Kernel#format.
    def public_method_of(receiver, name)
      PUBLIC_METHOD.bind_call(receiver, name)
    rescue ::NameError
      nil
    rescue ::TypeError
      # A BasicObject: Kernel's methods can't be bound to it.
      begin
        (class << receiver; self; end).public_instance_method(name)
      rescue ::NameError
        nil
      end
    end

    def resolve(const_name)
      # Only hits are cached: a class that isn't loaded yet may be later.
      @resolved[const_name] ||= (::Object.const_get(const_name) if ::Object.const_defined?(const_name))
    end

    def describe(receiver)
      klass, = core_type_of(receiver)
      return "a #{klass.name}" if klass
      return "a class or module" if ::Module === receiver

      "this object"
    end
  end
end
