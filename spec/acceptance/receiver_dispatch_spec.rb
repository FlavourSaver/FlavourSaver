require "tmpdir"
require "fileutils"
require "date"
require "delegate"
require "pathname"
require "stringio"
# All of it, deliberately: this is what a Rails application loads, and the
# methods it adds to String and Object are part of the surface under test.
require "active_support/all"
require "flavour_saver"
# ForbiddenMethodException is defined here, and flavour_saver only autoloads it.
require "flavour_saver/runtime"

# Regression specs for the bypass of GHSA-98g2-gr9f-f85r. The first fix judged
# the decorator; these cover the object the decorator forwards to.
describe "Dispatch to the object a template has reached" do
  let(:context) { Struct.new(:name, :items, :settings).new("ana", %w[a b], {"theme" => "dark"}) }

  def evaluate(template, ctx = context)
    FlavourSaver.evaluate(template, ctx)
  end

  def forbid
    raise_error(FlavourSaver::ForbiddenMethodException)
  end

  after { FlavourSaver.reset_allowed_methods }

  describe "refuses to turn a string into a constant" do
    let(:canary) { File.join(Dir.tmpdir, "fs_receiver_#{Process.pid}_#{rand(1 << 32)}") }

    after { FileUtils.rm_f(canary) }

    %w[constantize safe_constantize].each do |pivot|
      it "does not run a command via #{pivot}" do
        template = %({{#with "Kernel"}}{{#with #{pivot}}}{{system "touch #{canary}"}}{{/with}}{{/with}})
        expect { evaluate(template) }.to forbid
        expect(File.exist?(canary)).to be false
      end
    end

    it "does not read files" do
      expect { evaluate(%({{#with "File"}}{{#with constantize}}{{read "#{__FILE__}"}}{{/with}}{{/with}})) }.to forbid
    end

    it "does not disclose the environment" do
      expect { evaluate('{{#with "ENV"}}{{#with constantize}}{{to_h}}{{/with}}{{/with}}') }.to forbid
    end

    it "does not chain through const_get" do
      expect {
        evaluate('{{#with "Object"}}{{#with constantize}}{{#with (const_get "ENV")}}{{to_h}}{{/with}}{{/with}}{{/with}}')
      }.to forbid
    end

    it "refuses the path form on a context value" do
      expect { evaluate("{{name.constantize}}") }.to forbid
    end
  end

  # Independent of how the object was obtained: here the application hands it
  # over, so the string allowlist plays no part.
  describe "refuses receivers that aren't data" do
    holder = Struct.new(:value)

    {
      "a module" => [Kernel, "name"],
      "a class" => [File, "name"],
      "ENV" => [ENV, "to_h"],
      "a proc" => [proc { "called" }, "call"],
      "a method object" => ["x".method(:upcase), "call"],
      "an IO" => [$stdin, "fileno"],
      "a pathname" => [Pathname.new(__FILE__), "read"],
      "a thread" => [Thread.current, "name"]
    }.each do |description, (value, name)|
      it "refuses #{description}" do
        expect { evaluate("{{value.#{name}}}", holder.new(value)) }.to forbid
        expect { evaluate("{{#with value}}{{#{name}}}{{/with}}", holder.new(value)) }.to forbid
      end

      it "refuses segment literals on #{description}" do
        expect { evaluate("{{value.[PATH]}}", holder.new(value)) }.to forbid
      end
    end

    it "isn't fooled by a class that overrides is_a? and class" do
      liar = Class.new do
        def self.is_a?(*) = false
        def self.class = String
        def self.secret = "leaked"
      end
      expect { evaluate("{{value.secret}}", holder.new(liar)) }.to forbid
    end

    it "judges the target of a delegator" do
      expect { evaluate("{{value.constantize}}", holder.new(SimpleDelegator.new("Kernel"))) }.to forbid
      expect { evaluate("{{value.name}}", holder.new(SimpleDelegator.new(Kernel))) }.to forbid
      nested = SimpleDelegator.new(SimpleDelegator.new("Kernel"))
      expect { evaluate("{{value.constantize}}", holder.new(nested)) }.to forbid
    end

    # Past the unwrapping limit we don't know what is inside, so refuse.
    it "refuses a value wrapped in too many delegators" do
      wrap = ->(value, times) { times.times.inject(value) { |inner, _| SimpleDelegator.new(inner) } }
      limit = FlavourSaver::Dispatch::MAX_DELEGATION_DEPTH

      ["{{#each value}}{{this}}{{/each}}", "{{#value}}{{this}}{{/value}}"].each do |template|
        expect { evaluate(template, holder.new(wrap.call(ENV, limit + 1))) }.to forbid
        expect(evaluate(template, holder.new(wrap.call(%w[a b], 2)))).to eq "ab"
      end
      expect { evaluate("{{value.size}}", holder.new(wrap.call(%w[a b], limit + 1))) }.to forbid
    end

    it "judges the target of a DelegateClass, which defines real methods" do
      list = DelegateClass(Array).new([1, 2])
      expect { evaluate("{{value.clear}}", holder.new(list)) }.to forbid
      expect(list.size).to eq 2
      expect(evaluate("{{value.size}}", holder.new(list))).to eq "2"
      path = DelegateClass(Pathname).new(Pathname.new(__FILE__))
      expect { evaluate("{{value.read}}", holder.new(path)) }.to forbid
    end

    it "refuses a delegator's own plumbing" do
      wrapped = SimpleDelegator.new("a")
      expect { evaluate('{{value.__setobj__ "b"}}', holder.new(wrapped)) }.to forbid
      expect { evaluate("{{value.__getobj__}}", holder.new(wrapped)) }.to forbid
    end

    # The runtime calls #each itself, without dispatching it.
    it "refuses to iterate over them" do
      [ENV, StringIO.new("line"), SimpleDelegator.new(ENV)].each do |value|
        ["{{#each value}}{{this}}{{/each}}", "{{#value}}{{this}}{{/value}}"].each do |template|
          expect { evaluate(template, holder.new(value)) }.to forbid
        end
      end
    end
  end

  # SafeBuffer and HashWithIndifferentAccess subclass String and Hash and
  # redefine many of their methods, including ones that change the object in
  # place. Neither is frozen, even when built from a frozen literal, so one
  # shared across renders could be rewritten by one template for every later
  # render.
  describe "holds ActiveSupport's String and Hash subclasses to the list" do
    let(:footer) { "<p>Powered by Acme</p>".html_safe }
    let(:defaults) { {"reply_to" => "help@acme.test"}.with_indifferent_access }
    let(:shared) { Struct.new(:footer, :defaults).new(footer, defaults) }

    it "refuses methods that change them in place" do
      expect { evaluate('{{footer.replace "<script>steal()</script>"}}', shared) }.to forbid
      expect { evaluate('{{defaults.store "reply_to" "evil@attacker.test"}}', shared) }.to forbid
      expect { evaluate('{{defaults.delete "reply_to"}}', shared) }.to forbid
      expect(footer).to eq "<p>Powered by Acme</p>"
      expect(defaults["reply_to"]).to eq "help@acme.test"
    end

    it "refuses their methods that return a proc" do
      expect { evaluate("{{defaults.to_proc}}", shared) }.to forbid
    end

    it "still reads them" do
      expect(evaluate("{{footer}} {{footer.upcase}} {{defaults.[reply_to]}} {{defaults.size}}", shared))
        .to eq "<p>Powered by Acme</p> &lt;P&gt;POWERED BY ACME&lt;/P&gt; help@acme.test 1"
    end
  end

  describe "refuses methods that call another method by name" do
    it "refuses inject and reduce on arrays" do
      expect { evaluate('{{items.inject "concat"}}') }.to forbid
      expect { evaluate('{{items.reduce "concat"}}') }.to forbid
    end

    it "refuses inject on an application's Enumerable" do
      klass = Class.new do
        include Enumerable

        def each
          yield "a"
          yield "b"
        end
      end
      expect { evaluate('{{inject "concat"}}', klass.new) }.to forbid
      expect(evaluate("{{count}}", klass.new)).to eq "2"
    end
  end

  # An alias belongs to the class that made it, so judging it by its owner alone
  # would let the class rename its way past the gate.
  describe "judges an alias by the method it points to" do
    def allowed?(receiver, name)
      FlavourSaver::Dispatch.allowed?(receiver, name)
    end

    let(:klass) do
      Class.new do
        alias_method :relay, :send
        alias_method :attempt, :try
        def secret = "leaked"
        def hash = "mine"
        alias_method :digest, :hash
        alias_method :handle, :secret
      end
    end

    it "refuses an alias of a method every object has" do
      expect { evaluate('{{relay "secret"}}', klass.new) }.to forbid
      expect { evaluate('{{attempt "secret"}}', klass.new) }.to forbid
    end

    it "allows an alias of the application's own method" do
      expect(evaluate("{{digest}} {{handle}}", klass.new)).to eq "mine leaked"
    end

    # OpenStruct does this for every method. The lexer doesn't accept ! in a
    # name, but the gate mustn't depend on that, so ask it directly.
    it "refuses the ! aliases OpenStruct defines" do
      ostruct = Class.new do
        instance_methods.grep(/\w\z/).each { |name| alias_method :"#{name}!", name }
      end
      %i[send! public_send! __send__! instance_eval! instance_exec! method!].each do |name|
        expect(allowed?(ostruct.new, name)).to be(false), name.to_s
      end
    end

    it "holds aliases of core and Enumerable methods to the lists" do
      list = Class.new(Array) do
        alias_method :fold, :inject
        alias_method :total, :size
      end
      expect { evaluate('{{fold "concat"}}', list.new(%w[a b])) }.to forbid
      expect(evaluate("{{total}}", list.new(%w[a b]))).to eq "2"

      collection = Class.new do
        include Enumerable

        alias_method :fold, :inject
        alias_method :total, :count
        def each = yield("a")
      end
      expect { evaluate('{{fold "concat"}}', collection.new) }.to forbid
      expect(evaluate("{{total}}", collection.new)).to eq "1"
    end

    it "sees through aliases on delegators" do
      wrapper = Class.new(DelegateClass(Array)) do
        alias_method :relay, :public_send
        alias_method :wipe, :clear
        alias_method :unwrap, :__getobj__
        alias_method :total, :size
      end
      value = wrapper.new(%w[a b])
      %w[relay wipe unwrap].each { |name| expect { evaluate("{{#{name}}}", value) }.to forbid }
      expect(evaluate("{{total}}", value)).to eq "2"
    end
  end

  # The property the allowlist rests on. If an allowed method on a core value
  # could return something other than a core value, a template could leave data
  # through it. A new ActiveSupport release redefining one fails here.
  describe "allowed methods on core values return only core values" do
    def plain_data?(value)
      case value
      when Array, Set then value.all? { |v| plain_data?(v) }
      when Hash then value.all? { |k, v| plain_data?(k) && plain_data?(v) }
      when Module then false
      when String, Symbol, Numeric, nil, true, false, Range, Time, Date, Enumerator,
        ActiveSupport::TimeWithZone then true
      else false
      end
    end

    [
      "Kernel", "", :Kernel, 5, 1.5, 3r, 2i, BigDecimal("1.5"), nil, true, false,
      %w[Kernel ENV], [], {"Kernel" => "ENV"}, {}, (1..3), %w[a b].each,
      Time.now, Date.today, DateTime.now
    ].each do |value|
      it "holds for #{value.class} #{value.inspect}" do
        _, names = FlavourSaver::Dispatch.core_type_of(value)
        expect(names).not_to be_nil

        # Those that need an argument are covered by review of the list.
        callable = names.select { |n| value.respond_to?(n) && [0, -1].include?(value.method(n).arity) }
        expect(callable).not_to be_empty

        callable.each do |name|
          result = begin
            value.dup.public_send(name)
          rescue ArgumentError, TypeError, RangeError
            next
          end
          expect(plain_data?(result)).to be(true), "#{value.class}##{name} returned a #{result.class}"
        end
      end
    end
  end

  describe "still allows" do
    it "reading the context and its values" do
      expect(evaluate("{{name}} {{name.upcase}} {{name.size}} {{items.first}}")).to eq "ana ANA 3 a"
      expect(evaluate("{{items.[1]}} {{settings.[theme]}} {{settings.size}}")).to eq "b dark 1"
    end

    it "built-in block helpers over values" do
      expect(evaluate("{{#each items}}{{@index}}{{this}}{{/each}}")).to eq "0a1b"
      expect(evaluate("{{#with name}}{{capitalize}}{{/with}}")).to eq "Ana"
    end

    it "application methods that take arguments" do
      klass = Class.new { def greet(name) = "hi #{name}" }
      expect(evaluate('{{greet "bo"}}', klass.new)).to eq "hi bo"
    end

    it "methods served by method_missing" do
      klass = Class.new do
        def respond_to?(name, priv = false) = name.to_s == "dynamic" || super
        def method_missing(name, *) = "dyn" # standard:disable Style/MissingRespondToMissing
      end
      expect(evaluate("{{dynamic}}", klass.new)).to eq "dyn"
    end

    # public_send skips the private Kernel method, so the gate must too.
    it "a method_missing field named after a private Kernel method" do
      [Object, Hash].each do |parent|
        klass = Class.new(parent) do
          def respond_to_missing?(name, priv = false) = name == :format || super
          def method_missing(name, *) = (name == :format) ? "pdf" : super
        end
        expect(evaluate("{{format}}", klass.new)).to eq "pdf"
      end
    end

    it "helpers to call anything on the context they run in" do
      FlavourSaver.register_helper(:badge) { center(5, "-") + self[0] }
      expect(evaluate("{{#each items}}{{badge}}{{/each}}")).to eq "--a--a--b--b"
    ensure
      FlavourSaver::Helpers.deregister_helper(:badge)
    end

    it "methods a subclass of a core type defines" do
      klass = Class.new(Hash) { def title = "mine" }
      expect(evaluate("{{title}}", klass.new)).to eq "mine"
    end

    it "a delegator's own methods and allowed methods on its target" do
      klass = Class.new(SimpleDelegator) { def shout = __getobj__.upcase + "!" }
      expect(evaluate("{{shout}} {{upcase}}", klass.new("ana"))).to eq "ANA! ANA"
    end

    it "blank output for a method a value doesn't have" do
      expect(evaluate("{{name.nonsense}}")).to eq ""
    end
  end

  describe "FlavourSaver.allow_methods" do
    it "extends the list for one core type" do
      expect { evaluate("{{name.hex}}") }.to forbid
      FlavourSaver.allow_methods(String, :hex)
      expect(evaluate("{{name.hex}}")).to eq "ana".hex.to_s
    end

    it "rejects anything that isn't a core type, rather than doing nothing" do
      ["String", Object, Struct.new(:a)].each do |target|
        expect { FlavourSaver.allow_methods(target, :hex) }.to raise_error(ArgumentError)
      end
    end
  end
end
