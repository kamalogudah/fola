# MSpec shim for `fola spec --mspec`: just enough of ruby/mspec to run the
# ruby/spec files. Written to need as little of the language as possible, so a
# gap in Fola shows up as a failing spec rather than a broken runner.

class ExpectationNotMetError < StandardError
end

SpecExpectationNotMetError = ExpectationNotMetError

class SkipSpec < StandardError
end

def mspec_str(x)
  if x.is_a?(String)
    x
  elsif x.is_a?(Class)
    x.name.to_s
  elsif x.is_a?(Module)
    x.name.to_s
  else
    x.inspect
  end
end

$mspec_groups = []
$mspec_shared = {}
$mspec_stack = []

# ---------------------------------------------------------------- matchers

# `send` doesn't dispatch operator symbols yet, so binary operators are
# routed by hand.
def mspec_send(receiver, name, args)
  arg = args[0]
  if args.length == 1
    n = name.to_s
    return receiver + arg if n == "+"
    return receiver - arg if n == "-"
    return receiver * arg if n == "*"
    return receiver / arg if n == "/"
    return receiver % arg if n == "%"
    return receiver ** arg if n == "**"
    return receiver & arg if n == "&"
    return receiver | arg if n == "|"
    return receiver ^ arg if n == "^"
    return receiver << arg if n == "<<"
    return receiver >> arg if n == ">>"
    return receiver <=> arg if n == "<=>"
    return receiver == arg if n == "=="
    return receiver < arg if n == "<"
    return receiver <= arg if n == "<="
    return receiver > arg if n == ">"
    return receiver >= arg if n == ">="
    return receiver[arg] if n == "[]"
  end
  receiver.send(name, *args)
end

class MSpecMatcher
  def initialize(kind, expected = nil, extra = nil)
    @kind = kind
    @expected = expected
    @extra = extra
  end

  def matches?(actual)
    @actual = actual
    k = @kind
    if k == :equal
      @actual.equal?(@expected)
    elsif k == :eql
      @actual.eql?(@expected)
    elsif k == :be_nil
      @actual.nil?
    elsif k == :be_true
      @actual == true
    elsif k == :be_false
      @actual == false
    elsif k == :be_true_value
      @actual ? true : false
    elsif k == :be_false_value
      @actual ? false : true
    elsif k == :be_kind_of
      @actual.is_a?(@expected)
    elsif k == :be_an_instance_of
      @actual.instance_of?(@expected)
    elsif k == :be_empty
      @actual.empty?
    elsif k == :include
      @actual.include?(@expected)
    elsif k == :be_close
      diff = @actual - @expected
      diff = 0 - diff if diff < 0
      diff < @extra
    elsif k == :respond_to
      @actual.respond_to?(@expected)
    elsif k == :be_nan
      @actual != @actual
    elsif k == :be_ancestor_of
      @expected.ancestors.include?(@actual)
    elsif k == :raise_error
      matches_raise?(@actual)
    elsif k == :be_computed_by
      matches_computed?
    else
      raise "unsupported matcher #{k}"
    end
  end

  def matches_computed?
    @actual.each do |row|
      line = row.dup
      @receiver = line.shift
      @value = line.pop
      @arguments = line + @extra
      @computed = mspec_send(@receiver, @expected, @arguments)
      return false unless @computed == @value
    end
    true
  end

  def computed_call
    call = "#{@receiver.inspect}.#{@expected}"
    call = "#{call} from #{@arguments.map { |a| a.inspect }.join(", ")}" unless @arguments.empty?
    call
  end

  def matches_raise?(block)
    @raised = nil
    begin
      block.call
    rescue Exception => e
      @raised = e
    end
    return false if @raised.nil?
    return false unless @raised.is_a?(@expected)
    if @extra.nil?
      true
    elsif @extra.is_a?(String)
      @raised.message == @extra
    else
      true
    end
  end

  def failure_message
    if @kind == :raise_error
      if @raised.nil?
        "Expected #{mspec_str(@expected)} but no exception was raised"
      else
        "Expected #{mspec_str(@expected)} but got #{mspec_str(@raised.class)}: #{@raised.message}"
      end
    elsif @kind == :be_computed_by
      "Expected #{@value.inspect} to be computed by #{computed_call} (computed #{@computed.inspect} instead)"
    else
      "Expected #{mspec_str(@actual)} to #{@kind} #{mspec_str(@expected)}"
    end
  end

  def negative_failure_message
    "Expected #{mspec_str(@actual)} not to #{@kind} #{mspec_str(@expected)}"
  end
end

def mspec_fail(message)
  raise ExpectationNotMetError, message
end

class MSpecOperator
  def initialize(actual, positive)
    @actual = actual
    @positive = positive
  end

  def check(ok, op, expected)
    if @positive
      mspec_fail("Expected #{mspec_str(@actual)} #{op} #{mspec_str(expected)}") unless ok
    else
      mspec_fail("Expected #{mspec_str(@actual)} not #{op} #{mspec_str(expected)}") if ok
    end
    true
  end

  def pred(name, args)
    result = if args.size == 0
      @actual.send(name)
    elsif args.size == 1
      @actual.send(name, args[0])
    elsif args.size == 2
      @actual.send(name, args[0], args[1])
    else
      @actual.send(name, args[0], args[1], args[2])
    end
    check(result ? true : false, name.to_s, args[0])
  end

  def raise(exception = Exception, message = nil)
    matcher = MSpecMatcher.new(:raise_error, exception, message)
    ok = matcher.matches?(@actual)
    if @positive
      mspec_fail(matcher.failure_message) unless ok
    else
      mspec_fail(matcher.negative_failure_message) if ok
    end
    true
  end

  def ==(expected)
    check(@actual == expected, "==", expected)
  end

  def !=(expected)
    check(@actual != expected, "!=", expected)
  end

  def <(expected)
    check(@actual < expected, "<", expected)
  end

  def <=(expected)
    check(@actual <= expected, "<=", expected)
  end

  def >(expected)
    check(@actual > expected, ">", expected)
  end

  def >=(expected)
    check(@actual >= expected, ">=", expected)
  end

  def ===(expected)
    check(@actual === expected, "===", expected)
  end

  def =~(expected)
    check(@actual =~ expected, "=~", expected)
  end

  def instance_of?(*args)
    pred(:instance_of?, args)
  end

  def equal?(*args)
    pred(:equal?, args)
  end

  def is_a?(*args)
    pred(:is_a?, args)
  end

  def kind_of?(*args)
    pred(:kind_of?, args)
  end

  def include?(*args)
    pred(:include?, args)
  end

  def eql?(*args)
    pred(:eql?, args)
  end

  def nan?(*args)
    pred(:nan?, args)
  end

  def frozen?(*args)
    pred(:frozen?, args)
  end

  def exist?(*args)
    pred(:exist?, args)
  end

  def empty?(*args)
    pred(:empty?, args)
  end

  def start_with?(*args)
    pred(:start_with?, args)
  end

  def end_with?(*args)
    pred(:end_with?, args)
  end

  def respond_to?(*args)
    pred(:respond_to?, args)
  end

  def const_defined?(*args)
    pred(:const_defined?, args)
  end

  def matched?(*args)
    pred(:matched?, args)
  end

  def closed?(*args)
    pred(:closed?, args)
  end

  def finite?(*args)
    pred(:finite?, args)
  end

  def infinite?(*args)
    pred(:infinite?, args)
  end

  def valid?(*args)
    pred(:valid?, args)
  end

  def key?(*args)
    pred(:key?, args)
  end

  def nil?(*args)
    pred(:nil?, args)
  end

  def zero?(*args)
    pred(:zero?, args)
  end

  def positive?(*args)
    pred(:positive?, args)
  end

  def negative?(*args)
    pred(:negative?, args)
  end

  def integer?(*args)
    pred(:integer?, args)
  end

  def between?(*args)
    pred(:between?, args)
  end

  def method_defined?(*args)
    pred(:method_defined?, args)
  end

  def instance_method_defined?(*args)
    pred(:instance_method_defined?, args)
  end

  def public_method_defined?(*args)
    pred(:public_method_defined?, args)
  end

  def private_method_defined?(*args)
    pred(:private_method_defined?, args)
  end

  def dup?(*args)
    pred(:dup?, args)
  end

  def lambda?(*args)
    pred(:lambda?, args)
  end

  def ancestors?(*args)
    pred(:ancestors?, args)
  end

  def exclude_end?(*args)
    pred(:exclude_end?, args)
  end

  def readable?(*args)
    pred(:readable?, args)
  end

  def writable?(*args)
    pred(:writable?, args)
  end

  def directory?(*args)
    pred(:directory?, args)
  end

  def file?(*args)
    pred(:file?, args)
  end

  def tainted?(*args)
    pred(:tainted?, args)
  end

  def ascii_only?(*args)
    pred(:ascii_only?, args)
  end

  def alive?(*args)
    pred(:alive?, args)
  end

  def stop?(*args)
    pred(:stop?, args)
  end

  def equal_value?(*args)
    pred(:equal_value?, args)
  end

  def match?(*args)
    pred(:match?, args)
  end

  def casecmp?(*args)
    pred(:casecmp?, args)
  end

  def real?(*args)
    pred(:real?, args)
  end

  def tty?(*args)
    pred(:tty?, args)
  end

  def eof?(*args)
    pred(:eof?, args)
  end

  def sync(*args)
    pred(:sync, args)
  end

  def eql_value?(*args)
    pred(:eql_value?, args)
  end
end

def mspec_should(actual, matcher = nil)
  return MSpecOperator.new(actual, true) if matcher.nil?
  unless matcher.matches?(actual)
    mspec_fail(matcher.failure_message)
  end
  true
end

def mspec_should_not(actual, matcher = nil)
  return MSpecOperator.new(actual, false) if matcher.nil?
  if matcher.matches?(actual)
    mspec_fail(matcher.negative_failure_message)
  end
  true
end

def equal(expected)
  MSpecMatcher.new(:equal, expected)
end

def eql(expected)
  MSpecMatcher.new(:eql, expected)
end

def be_nil
  MSpecMatcher.new(:be_nil)
end

def be_true
  MSpecMatcher.new(:be_true)
end

def be_false
  MSpecMatcher.new(:be_false)
end

def be_true_value
  MSpecMatcher.new(:be_true_value)
end

def be_false_value
  MSpecMatcher.new(:be_false_value)
end

def be_kind_of(klass)
  MSpecMatcher.new(:be_kind_of, klass)
end

def be_an_instance_of(klass)
  MSpecMatcher.new(:be_an_instance_of, klass)
end

def be_empty
  MSpecMatcher.new(:be_empty)
end

def be_nan
  MSpecMatcher.new(:be_nan)
end

def be_close(expected, tolerance)
  MSpecMatcher.new(:be_close, expected, tolerance)
end

def be_computed_by(sym, *args)
  MSpecMatcher.new(:be_computed_by, sym, args)
end

def be_ancestor_of(klass)
  MSpecMatcher.new(:be_ancestor_of, klass)
end

def respond_to_matcher(name)
  MSpecMatcher.new(:respond_to, name)
end

def raise_error(klass = Exception, message = nil)
  MSpecMatcher.new(:raise_error, klass, message)
end

def include_matcher(item)
  MSpecMatcher.new(:include, item)
end

# ---------------------------------------------------------------- ScratchPad

module ScratchPad
  def self.clear
    @record = nil
  end

  def self.record(obj)
    @record = obj
  end

  def self.<<(obj)
    @record << obj
  end

  def self.recorded
    @record
  end

  def self.formatted
    @record.join("\n")
  end
end

# ---------------------------------------------------------------- helpers

def bignum_value(plus = 0)
  (2 ** 63) + plus
end

def nan_value
  0.0 / 0.0
end

def infinity_value
  1.0 / 0.0
end

def fixnum_max
  (2 ** 62) - 1
end

def fixnum_min
  0 - (2 ** 62)
end

# ---------------------------------------------------------------- guards

def mspec_version_ok?(spec)
  true
end

# What fola reports to guards. Mirrors the Ruby it aims to be compatible with.
MSPEC_RUBY_VERSION = "3.4.0"
MSPEC_PLATFORM = "x86_64-linux"
MSPEC_OS = "linux"

# "3.4" / "3.4.0" / "" -> [3, 4, 0]; shorter versions are padded with zeros.
def mspec_version_parts(v)
  parts = v.to_s.split(".").map { |x| x.to_i }
  parts << 0 while parts.size < 3
  parts
end

# -1, 0 or 1, like <=> on versions.
def mspec_version_cmp(a, b)
  x = mspec_version_parts(a)
  y = mspec_version_parts(b)
  i = 0
  while i < 3
    return -1 if x[i] < y[i]
    return 1 if x[i] > y[i]
    i += 1
  end
  0
end

# A guard requirement is a version String (>= it) or a Range of Strings.
def mspec_requirement_met?(req)
  if req.is_a?(String)
    return mspec_version_cmp(MSPEC_RUBY_VERSION, req) >= 0
  end
  lo = req.begin
  hi = req.end
  excl = req.exclude_end?
  return false if lo && mspec_version_cmp(MSPEC_RUBY_VERSION, lo) < 0
  if hi
    c = mspec_version_cmp(MSPEC_RUBY_VERSION, hi)
    return false if c > 0 || (c == 0 && excl)
  end
  true
end

# ruby_version_is takes the requirement last; ruby_bug takes a bug id first.
def mspec_version_guard(args)
  mspec_requirement_met?(args.last)
end

def mspec_os_match?(name)
  name = name.to_s
  return false if name == "windows"
  MSPEC_PLATFORM.include?(name)
end

# platform_is :linux, c_long_size: 64 -- every option must match, and at
# least one OS if any are given.
def mspec_platform_match?(args)
  oses = []
  opts = {}
  args.each do |a|
    if a.is_a?(Hash)
      opts = a
    else
      oses << a
    end
  end
  return false if !oses.empty? && !oses.any? { |o| mspec_os_match?(o) }
  opts.each do |k, v|
    if k == :c_long_size || k == :pointer_size || k == :wordsize
      return false if v != 64
    end
  end
  true
end

# ---------------------------------------------------------------- groups

class MSpecContext
  def mock(name = nil, options = {})
    MSpecMockObject.new(name, options)
  end

  def mock_numeric(name = nil, options = {})
    MSpecNumericMockObject.new(name, options)
  end

  def mock_to_path(path)
    obj = MSpecMockObject.new('path')
    obj.should_receive(:to_path).and_return(path)
    obj
  end
end

# Small MSpec doubles used by ruby/spec. Keep these separate from the
# FolaSpec expectation objects: the MSpec runner evaluates examples through
# MSpecContext and does not enter FolaSpec's per-example execution path.
class MSpecMockProxy
  def initialize(target, method)
    @target = target
    @method = method
    @returns = []
    @expected_args = nil
    @expected_count = 1
    @calls = 0
    @raising = nil
    @target.mspec_mock_returns[@method] = self
    $mspec_mock_proxies << self if $mspec_mock_proxies
  end

  def and_return(*values)
    @returns = values
    @target.mspec_mock_returns[@method] = self
    self
  end

  def with(*args)
    @expected_args = args
    self
  end

  def any_number_of_times
    @expected_count = :any
    self
  end

  def at_least(count)
    @expected_count = [:at_least, count]
    self
  end

  def exactly(count)
    @expected_count = count
    self
  end

  def once
    exactly(1)
  end

  def twice
    exactly(2)
  end

  def times
    self
  end

  def and_raise(exception = RuntimeError)
    @raising = exception
    self
  end

  def call(args)
    if !@expected_args.nil? && @expected_args != args
      raise "mock #{@method} called with unexpected arguments"
    end
    @calls += 1
    if @raising
      raise(@raising.is_a?(String) ? @raising : @raising)
    end
    return nil if @returns.empty?
    @returns.size == 1 ? @returns[0] : @returns.shift
  end

  def verify
    ok = if @expected_count == :any
      true
    elsif @expected_count.is_a?(Array)
      @calls >= @expected_count[1]
    else
      @calls == @expected_count
    end
    raise "expected #{@method} #{@expected_count} times, received #{@calls}" unless ok
  end
end

class MSpecMockObject
  def initialize(name = nil, options = {})
    @name = name
    @mspec_mock_returns = {}
    @mspec_mock_null = options[:null_object]
  end

  def should_receive(method)
    MSpecMockProxy.new(self, method.to_sym)
  end

  def should_not_receive(method)
    MSpecMockProxy.new(self, method.to_sym).exactly(0)
  end

  def mspec_mock_returns
    @mspec_mock_returns
  end

  def method_missing(method, *args, &block)
    proxy = @mspec_mock_returns[method.to_sym]
    return proxy.call(args) unless proxy.nil?
    return self if @mspec_mock_null
    super
  end

  def respond_to_missing?(method, include_private = false)
    @mspec_mock_returns.key?(method.to_sym) || @mspec_mock_null || super
  end
end

def mock(name = nil, options = {})
  MSpecMockObject.new(name, options)
end

def mock_numeric(name = nil, options = {})
  MSpecNumericMockObject.new(name, options)
end

def mock_to_path(path)
  obj = MSpecMockObject.new('path')
  obj.should_receive(:to_path).and_return(path)
  obj
end

TOLERANCE = 0.00003
TIME_TOLERANCE = 20.0

class MSpecNumericMockObject < Numeric
  def initialize(name = nil, options = {})
    @name = name
    @mspec_mock_returns = {}
    @mspec_mock_null = options[:null_object]
  end

  def should_receive(method)
    MSpecMockProxy.new(self, method.to_sym)
  end

  def should_not_receive(method)
    MSpecMockProxy.new(self, method.to_sym).exactly(0)
  end

  def mspec_mock_returns
    @mspec_mock_returns
  end

  def method_missing(method, *args, &block)
    returns = @mspec_mock_returns[method.to_sym]
    return returns.shift unless returns.nil? || returns.empty?
    return self if @mspec_mock_null
    super
  end

  def mspec_dispatch(method, *args)
    proxy = @mspec_mock_returns[method]
    return proxy.call(args) unless proxy.nil?
    return self if @mspec_mock_null
    method_missing(method, *args)
  end

  def to_f
    mspec_dispatch(:to_f)
  end

  def finite?
    returns = @mspec_mock_returns[:finite?]
    return returns.shift unless returns.nil? || returns.empty?
    true
  end

  def arg
    proxy = @mspec_mock_returns[:arg]
    return proxy.call([]) unless proxy.nil?
    self < 0 ? Math::PI : 0
  end

  def <(other)
    mspec_dispatch(:<, other)
  end

  def >(other)
    mspec_dispatch(:>, other)
  end

  def ==(other)
    mspec_dispatch(:==, other)
  end

  def -(other)
    mspec_dispatch(:-, other)
  end

  def *(other)
    mspec_dispatch(:*, other)
  end

  def /(other)
    mspec_dispatch(:/, other)
  end

  def ceil(*args)
    mspec_dispatch(:ceil, *args)
  end

  def floor(*args)
    mspec_dispatch(:floor, *args)
  end

  def round(*args)
    mspec_dispatch(:round, *args)
  end

  def truncate(*args)
    mspec_dispatch(:truncate, *args)
  end

  def to_i
    mspec_dispatch(:to_i)
  end

  def to_int
    mspec_dispatch(:to_int)
  end

  def to_r
    mspec_dispatch(:to_r)
  end

  def numerator
    mspec_dispatch(:numerator)
  end

  def coerce(other)
    mspec_dispatch(:coerce, other)
  end

  def zero?
    mspec_dispatch(:zero?)
  end

  def negative?
    mspec_dispatch(:negative?)
  end

  def positive?
    mspec_dispatch(:positive?)
  end

  def respond_to_missing?(method, include_private = false)
    @mspec_mock_returns.key?(method.to_sym) || @mspec_mock_null || super
  end
end

class MSpecGroup
  def initialize(desc, parent)
    @desc = desc
    @parent = parent
    @examples = []
    @children = []
    @befores = []
    @afters = []
    @before_all = []
    @after_all = []
    @all_ran = false
    @ivars = {}
    @errors = []
  end

  def errors
    @errors
  end

  def desc
    @desc
  end

  def parent
    @parent
  end

  def examples
    @examples
  end

  def children
    @children
  end

  def befores
    @befores
  end

  def afters
    @afters
  end

  def before_all
    @before_all
  end

  def after_all
    @after_all
  end

  def all_ran
    @all_ran
  end

  def all_ran=(value)
    @all_ran = value
  end

  def shared_ctx
    @shared_ctx
  end

  def shared_ctx=(value)
    @shared_ctx = value
  end

  def ivars
    @ivars
  end

  def full_name
    if @parent.nil?
      mspec_str(@desc)
    else
      "#{@parent.full_name} #{mspec_str(@desc)}"
    end
  end

  def it(desc = "", &block)
    @examples << [desc, block]
  end

  def it_should_behave_like(name, *args)
    it_behaves_like(name, args[0], args[1])
  end

  def it_behaves_like(name, meth = nil, obj = nil)
    shared = $mspec_shared[name]
    raise "shared spec #{name} not found" if shared.nil?
    group = MSpecGroup.new(name, self)
    group.ivars[:@method] = meth
    group.ivars[:@object] = obj
    @children << group
    group.instance_eval(&shared)
  end

  def describe(desc = nil, options = nil, &block)
    mspec_describe(desc, options, self, &block)
  end

  def context(desc = nil, options = nil, &block)
    mspec_describe(desc, options, self, &block)
  end

  def before(kind = :each, &block)
    if kind == :all
      @before_all << block
    else
      @befores << block
    end
  end

  def after(kind = :each, &block)
    if kind == :all
      @after_all << block
    else
      @afters << block
    end
  end

  def it_is_skipped(*args)
  end

  def ruby_version_is(*args, &block)
    mspec_version_guard(args) ? block.call : nil
  end

  def ruby_bug(*args, &block)
    mspec_version_guard(args) ? nil : block.call
  end

  def platform_is(*args, &block)
    mspec_platform_match?(args) ? block.call : nil
  end

  def platform_is_not(*args, &block)
    mspec_platform_match?(args) ? nil : block.call
  end

  def not_supported_on(*args, &block)
    block.call
  end

  def guard(&check)
    nil
  end

  def with_feature(*args, &block)
    block.call
  end

  def without_feature(*args, &block)
    nil
  end

  def conflicts_with(*args, &block)
    block.call
  end

  def big_endian(&block)
    nil
  end

  def little_endian(&block)
    block.call
  end

  def as_superuser(&block)
    nil
  end

  def as_user(&block)
    block.call
  end

  def with_timezone(*args, &block)
    block.call
  end
end

def mspec_describe(desc, options, parent, &block)
  if options.is_a?(Hash) && options[:shared]
    $mspec_shared[desc] = block
    return nil
  end
  group = MSpecGroup.new(desc, parent)
  if parent.nil?
    $mspec_groups << group
  else
    parent.children << group
  end
  begin
    group.instance_eval(&block)
  rescue Exception => e
    group.errors << "#{mspec_str(e.class)}: #{e.message}"
  end
  group
end

def describe(desc = nil, options = nil, &block)
  mspec_describe(desc, options, nil, &block)
end

def ruby_version_is(*args, &block)
  mspec_version_guard(args) ? block.call : nil
end

def ruby_bug(*args, &block)
  mspec_version_guard(args) ? nil : block.call
end

def platform_is(*args, &block)
  mspec_platform_match?(args) ? block.call : nil
end

def platform_is_not(*args, &block)
  mspec_platform_match?(args) ? nil : block.call
end

def not_supported_on(*args, &block)
  block.call
end

def with_feature(*args, &block)
  block.call
end

def without_feature(*args, &block)
  nil
end

# ---------------------------------------------------------------- filesystem helpers

SPEC_TEMP_DIR = File.join(Dir.pwd, "rubyspec_temp", Process.pid.to_s)
SPEC_TEMP_UNIQUIFIER = [0]

def mkdir_p(path)
  expanded = File.expand_path(path)
  return if File.directory?(expanded)

  parent = File.dirname(expanded)
  mkdir_p(parent) unless parent == expanded
  raise ArgumentError, "path component of #{path} is a file" if File.file?(expanded)
  Dir.mkdir(expanded)
end

def tmp(name, uniquify = true)
  mkdir_p SPEC_TEMP_DIR unless Dir.exist?(SPEC_TEMP_DIR)
  if uniquify && !name.empty?
    slash = name.rindex("/")
    index = slash ? slash + 1 : 0
    SPEC_TEMP_UNIQUIFIER[0] += 1
    name = name[0, index] + "#{SPEC_TEMP_UNIQUIFIER[0]}-" + name[index, name.length]
  end
  File.join(SPEC_TEMP_DIR, name)
end

def touch(name, mode = "w")
  mkdir_p File.dirname(name)
  File.open(name, mode) do |file|
    yield file if block_given?
  end
end

def rm_r(*paths)
  paths.each do |path|
    path = File.expand_path(path)
    prefix = SPEC_TEMP_DIR
    unless path[0, prefix.size] == prefix
      raise ArgumentError, "#{path} is not prefixed by #{prefix}"
    end
    if File.symlink?(path)
      File.unlink(path)
    elsif File.directory?(path)
      Dir.entries(path).each do |entry|
        rm_r(File.join(path, entry)) unless entry == "." || entry == ".."
      end
      Dir.rmdir(path)
    elsif File.exist?(path)
      File.delete(path)
    end
  end
end

# ---------------------------------------------------------------- Kernel#Integer

def mspec_integer_error(exception, klass, message)
  return nil if exception == false
  raise klass, message
end

def mspec_digit_value(ch)
  code = ch.ord
  if code >= 48 && code <= 57
    code - 48
  elsif code >= 97 && code <= 122
    code - 87
  elsif code >= 65 && code <= 90
    code - 55
  else
    99
  end
end

def mspec_parse_integer(str, base)
  s = str.strip
  invalid = "invalid value for Integer(): #{str.inspect}"
  return [nil, "string contains null byte"] if str.include?("\0")
  return [nil, invalid] if s.empty?
  negative = false
  if s[0] == "-"
    negative = true
    s = s[1, s.length]
  elsif s[0] == "+"
    s = s[1, s.length]
  end
  prefix = s.length > 1 && s[0] == "0" ? s[1].downcase : nil
  if prefix == "x" && (base.nil? || base == 16)
    base = 16
    s = s[2, s.length]
  elsif prefix == "b" && (base.nil? || base == 2)
    base = 2
    s = s[2, s.length]
  elsif prefix == "o" && (base.nil? || base == 8)
    base = 8
    s = s[2, s.length]
  elsif prefix == "d" && (base.nil? || base == 10)
    base = 10
    s = s[2, s.length]
  elsif s.length > 1 && s[0] == "0" && base.nil?
    base = 8
    s = s[1, s.length]
  end
  base = 10 if base.nil?
  return [nil, "invalid radix #{base}"] if base < 2 || base > 36
  return [nil, invalid] if s.empty?
  result = 0
  previous_underscore = true
  i = 0
  while i < s.length
    ch = s[i]
    i += 1
    if ch == "_"
      return [nil, invalid] if previous_underscore
      previous_underscore = true
    else
      digit = mspec_digit_value(ch)
      return [nil, invalid] if digit >= base
      result = result * base + digit
      previous_underscore = false
    end
  end
  return [nil, invalid] if previous_underscore
  [negative ? -result : result, nil]
end

def Integer(value, base = nil, options = nil)
  if base.is_a?(Hash)
    options = base
    base = nil
  end
  exception = options.nil? ? true : options[:exception]
  if value.is_a?(String)
    parsed = mspec_parse_integer(value, base)
    return mspec_integer_error(exception, ArgumentError, parsed[1]) if parsed[0].nil?
    return parsed[0]
  end
  unless base.nil?
    return mspec_integer_error(exception, ArgumentError, "base specified for non string value")
  end
  if value.is_a?(Integer)
    value
  elsif value.is_a?(Float)
    if value.nan? || value.infinite?
      mspec_integer_error(exception, FloatDomainError, value.to_s)
    else
      value.to_i
    end
  elsif value.nil?
    mspec_integer_error(exception, TypeError, "can't convert nil into Integer")
  elsif value.respond_to?(:to_int)
    value.to_int
  elsif value.respond_to?(:to_i)
    value.to_i
  else
    mspec_integer_error(exception, TypeError, "can't convert #{value.class} into Integer")
  end
end

module Kernel
  def self.Integer(value, base = nil, options = nil)
    Integer(value, base, options)
  end
end

# ---------------------------------------------------------------- runner

class MSpecRunner
  def self.run(path)
    @passed = 0
    @failed = 0
    @errored = 0
    @lines = []
    $mspec_groups.each { |g| run_group(g) }
    puts "MSPEC-RESULT #{path} passed=#{@passed} failed=#{@failed} errored=#{@errored}"
    @lines.each { |l| puts l }
    $mspec_groups = []
  end

  def self.chain(group)
    list = []
    g = group
    until g.nil?
      list << g
      g = g.parent
    end
    list.reverse
  end

  def self.run_group(group)
    chain = chain(group)
    group.errors.each do |message|
      @errored += 1
      @lines << "MSPEC-ERROR #{group.full_name} (describe body) :: #{message}"
    end
    group.examples.each do |entry|
      run_example(group, chain, entry[0], entry[1])
    end
    group.children.each { |c| run_group(c) }
    run_after_all(group, chain)
  end

  # before(:all)/after(:all) state lives in one context shared by every
  # example under the outermost group that declares either hook.
  def self.shared_context(chain)
    chain.each do |g|
      next if g.before_all.empty? && g.after_all.empty?
      g.shared_ctx = MSpecContext.new if g.shared_ctx.nil?
      return g.shared_ctx
    end
    nil
  end

  def self.run_after_all(group, chain)
    return if group.after_all.empty? || !group.all_ran
    ctx = shared_context(chain)
    group.after_all.each do |a|
      begin
        ctx.instance_eval(&a)
      rescue Exception => e
        @errored += 1
        @lines << "MSPEC-ERROR #{group.full_name} (after :all) :: #{mspec_str(e.class)}: #{e.message}"
      end
    end
  end

  def self.run_example(group, chain, desc, block)
    $mspec_mock_proxies = []
    ctx = shared_context(chain)
    ctx = MSpecContext.new if ctx.nil?
    meth = nil
    obj = nil
    chain.each do |g|
      meth = g.ivars[:@method] if g.ivars.key?(:@method)
      obj = g.ivars[:@object] if g.ivars.key?(:@object)
    end
    ctx.instance_eval do
      @method = meth
      @object = obj
    end
    name = "#{group.full_name} #{mspec_str(desc)}"
    begin
      chain.each do |g|
        next if g.all_ran
        g.all_ran = true
        g.before_all.each { |b| ctx.instance_eval(&b) }
      end
      chain.each do |g|
        g.befores.each { |b| ctx.instance_eval(&b) }
      end
      ctx.instance_eval(&block)
      $mspec_mock_proxies.each { |proxy| proxy.verify }
      @passed += 1
    rescue ExpectationNotMetError => e
      @failed += 1
      @lines << "MSPEC-FAIL #{name} :: #{e.message}"
    rescue Exception => e
      @errored += 1
      @lines << "MSPEC-ERROR #{name} :: #{mspec_str(e.class)}: #{e.message}"
    end
    chain.reverse.each do |g|
      g.afters.each do |a|
        begin
          ctx.instance_eval(&a)
        rescue Exception => e
          @errored += 1
          @lines << "MSPEC-ERROR #{name} (after) :: #{mspec_str(e.class)}: #{e.message}"
        end
      end
    end
    $mspec_mock_proxies = nil
  end
end
