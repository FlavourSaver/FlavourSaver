require "delegate"

module FlavourSaver
  module Helpers
    class Defaults
      def with(args)
        yield.contents args
      end

      def each(collection)
        Dispatch.check_iterable!(collection)
        r = []
        count = 0
        collection.each do |element|
          locals = {
            "index" => count,
            "last" => count == collection.size - 1,
            "first" => count == 0
          }

          locals["key"], element = element if collection.is_a?(Hash)

          r << yield.contents(element, locals)
          count += 1
        end
        yield.rendered!
        r.join ""
      end

      def if(value)
        if truthy?(value)
          yield.contents
        else
          yield.inverse
        end
      end

      def unless(value, &b)
        self.if(!truthy?(value), &b)
      end

      def this
        @source || self
      end

      def log(message)
        FS.logger.debug("FlavourSaver: #{message}")
        ""
      end

      private

      # Think of this as a compatability layer to make Ruby conditionals
      # behave like JavaScript conditionals.
      def truthy?(value)
        value = false if value.respond_to?(:size) && (value.size == 0)
        value = false if value.respond_to?(:zero?) && value.zero?
        value
      end
    end

    class Decorator < Defaults
      def initialize(locals, source)
        @source = source
        mixin = Module.new do
          locals.each do |name, impl|
            define_method name, &impl
          end
        end
        extend(mixin)
      end

      # The wrapped object. Not an instance method, which a helper or local of
      # the same name could replace.
      def self.source_of(decorator)
        decorator.instance_variable_get(:@source)
      end

      def array?
        !!@source.is_a?(Array)
      end

      def [](accessor)
        return unless @source
        if array?
          if accessor.match?(/[0-9]+/)
            return @source.at(accessor.to_i)
          end
        end
        @source[accessor]
      end

      def respond_to?(name)
        super || @source.respond_to?(name)
      end

      # Defining respond_to_missing? would change what #method returns, which
      # Runtime#forbidden_method? relies on. See the SECURITY note below.
      def method_missing(name, *args, &b) # standard:disable Style/MissingRespondToMissing
        # I would rather have it raise a NameError, but Moustache
        # compatibility requires that missing helpers return
        # nothing. A good place for bugs to hide.
        #
        # SECURITY: public_send here is load-bearing, not stylistic. Do not
        # change it back to send.
        #
        # Private Kernel methods -- system, eval, exec, fork -- are deliberately
        # not refused by Runtime#forbidden_method?, because refusing them would
        # also refuse the ~60 context methods that share a name with one. They
        # are safe because they cannot be reached: public_send skips them, so
        # they arrive here, and this call skips them again.
        #
        # That makes this the only thing standing between a context that
        # overreports respond_to? -- a proxy or delegator answering true to
        # everything -- and arbitrary command execution. Reverting it to send
        # reopens {{system "..."}} on such a context; verified, not theorised.
        #
        # public_send alone isn't enough. system is private on most objects but
        # public on Kernel itself, and a template can choose which object it calls.
        # So Runtime#evaluate_call also runs Dispatch.check! before a template's call
        # gets here. The check isn't in this method because helpers also come through
        # here, and they are trusted.
        @source.public_send(name, *args, &b) if @source.respond_to? name
      end
    end

    module_function

    def registered_helpers
      @registered_helpers ||= {}
    end

    def register_helper(method, &b)
      if !method.is_a?(Symbol) && method.respond_to?(:name)
        registered_helpers[method.name.to_sym] = method
      elsif b
        registered_helpers[method.to_sym] = b
      end
    end

    def deregister_helper(*names)
      names.each do |name|
        registered_helpers.delete(name.to_sym)
      end
    end

    def reset_helpers
      @registered_helpers = {}
    end

    def decorate_with(context, helper_names = [], locals = {})
      helpers = if helper_names.any?
        helper_symbols = helper_names.map(&:to_sym)
        registered_helpers.select { |k, v| helper_symbols.member? k }
      else
        registered_helpers
      end
      helpers = helpers.merge(locals)
      Decorator.new(helpers, context)
    end
  end
end
