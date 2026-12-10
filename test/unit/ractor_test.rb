# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

class RactorTest < Minitest::Test
  ANDROID = "Mozilla/5.0 (Linux; Android 13; SM-S918B) AppleWebKit/537.36 " \
            "(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
  MAC = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " \
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 " \
        "Safari/605.1.15"
  GOOGLEBOT = "Mozilla/5.0 (compatible; Googlebot/2.1; " \
              "+http://www.google.com/bot.html)"

  module Externalhit
    def self.call(ua, _browser)
      ua.include?("externalhit")
    end
  end

  setup do
    @experimental = Warning[:experimental]
    Warning[:experimental] = false
  end

  teardown do
    Warning[:experimental] = @experimental
  end

  def skip_without_ractors
    skip "needs Ruby 4.0 (Ractor::Port)" unless defined?(Ractor::Port)
  end

  def as_non_main_ractor
    original = Browser.method(:main_ractor?)
    Browser.define_singleton_method(:main_ractor?) { false }
    yield
  ensure
    Browser.define_singleton_method(:main_ractor?, original)
  end

  def in_ractor(*args, &block)
    Ractor.new(*args, &block).value
  end

  # Runs +script+ in a fresh process, because the snapshot freezes the
  # registries. Coverage is reported back into this run.
  def run_script(script)
    prelude = <<~RUBY
      require "simplecov"
      SimpleCov.command_name "ractor_test_\#{Process.pid}"
      SimpleCov.formatter = Class.new { def format(*) = nil }
      SimpleCov.start { add_filter %r{/test/} }
      Warning[:experimental] = false
      require "browser"
    RUBY

    output, error, status =
      Open3.capture3(RbConfig.ruby, "-Ilib", "-e", "#{prelude}\n#{script}")

    assert_predicate status, :success?, error
    output.lines.map(&:chomp)
  end

  test "detects the browser with the default copy" do
    skip_without_ractors

    result = in_ractor(ANDROID) do |ua|
      browser = Browser.new(ua)

      [browser.name, browser.version, browser.chrome?, browser.to_s]
    end

    assert_equal(
      ["Chrome", "120", true, "samsung chrome mobile android webkit"],
      result
    )
  end

  test "detects platform and device with the default copy" do
    skip_without_ractors

    result = in_ractor(ANDROID, MAC) do |android, mac|
      [
        Browser.new(android).platform.name,
        Browser.new(android).device.name,
        Browser.new(mac).platform.id
      ]
    end

    assert_equal ["Android", "Samsung SM-S918B", :mac], result
  end

  test "detects bots and search engines with the default copy" do
    skip_without_ractors

    result = in_ractor(GOOGLEBOT, MAC) do |bot, mac|
      [
        Browser.new(bot).bot?,
        Browser.new(bot).bot.name,
        Browser.new(bot).bot.search_engine?,
        Browser.new(mac).bot?
      ]
    end

    assert_equal [true, "Google Bot", true, false], result
  end

  test "parses accept language with the default copy" do
    skip_without_ractors

    result = in_ractor do
      Browser::AcceptLanguage.parse("en-US,pt;q=0.8").map(&:name)
    end

    assert_equal ["English/United States", "Portuguese"], result
  end

  test "returns the same results as the main ractor" do
    skip_without_ractors

    uas = Browser.user_agents.values.flatten
    expected = uas.map {|ua| snapshot_of(ua) }
    actual = in_ractor(uas) do |list|
      list.map do |ua|
        browser = Browser.new(ua)

        [
          browser.name, browser.version, browser.platform.id,
          browser.device.name, browser.bot?, browser.meta, browser.to_s
        ]
      end
    end

    assert_equal expected, actual
  end

  test "ignores main customizations without a snapshot" do
    skip_without_ractors

    Browser::Bot.matchers << Externalhit

    assert Browser.new("externalhit").bot?
    refute(in_ractor { Browser.new("externalhit").bot? })
  ensure
    Browser::Bot.matchers.delete(Externalhit)
  end

  test "shares a snapshot with ractors created after it" do
    skip_without_ractors

    output = run_script(<<~RUBY)
      module Externalhit
        def self.call(ua, _browser) = ua.include?("externalhit")
      end

      Browser::Bot.matchers << Externalhit
      Browser::Bot.matchers << Ractor.shareable_proc {|ua, _| ua == "proc" }
      Browser::Bot.bots["coolbot"] = "Cool Bot"
      Browser.make_ractor_shareable!

      puts Ractor.new { Browser.new("externalhit").bot? }.value
      puts Ractor.new { Browser.new("proc").bot? }.value
      puts Ractor.new { Browser.new("coolbot").bot.name }.value
      puts Ractor.new { Browser.new("Chrome/100 Safari").bot? }.value
      puts Browser.ractor_registry(:bots).equal?(Browser::Bot.bots)
    RUBY

    assert_equal ["true", "true", "Cool Bot", "false", "true"], output
  end

  test "freezes registries after the snapshot" do
    skip_without_ractors

    output = run_script(<<~RUBY)
      Browser.make_ractor_shareable!

      [
        -> { Browser::Bot.matchers << :matcher },
        -> { Browser::Bot.bots.merge!("x" => "X") },
        -> { Browser::Bot.search_engines.merge!("x" => "X") },
        -> { Browser::Bot.bot_exceptions << "x" },
        -> { Browser.matchers << Browser::Chrome },
        -> { Browser::Platform.matchers.clear },
        -> { Browser::Device.matchers.clear },
        -> { Browser::Meta.rules.clear }
      ].each do |mutation|
        mutation.call
      rescue FrozenError => error
        puts error.class
      end
    RUBY

    assert_equal ["FrozenError"] * 8, output
  end

  test "keeps registries mutable when the snapshot fails" do
    skip_without_ractors

    output = run_script(<<~RUBY)
      Browser::Bot.matchers << ->(ua, _browser) { ua.include?("x") }

      begin
        Browser.make_ractor_shareable!
      rescue Browser::Error => error
        puts error.message[/can't be made shareable/]
      end

      puts Browser::Bot.bots.frozen?
      puts Browser.matchers.frozen?
    RUBY

    assert_equal ["can't be made shareable", "false", "false"], output
  end

  test "requires the main ractor to take the snapshot" do
    skip_without_ractors

    error = assert_raises(Ractor::RemoteError) do
      in_ractor do
        Thread.current.report_on_exception = false
        Browser.make_ractor_shareable!
      end
    end

    assert_instance_of Browser::Error, error.cause
    assert_match(/main Ractor/, error.cause.message)
  end

  test "mutates registries on main without a snapshot" do
    Browser::Bot.matchers << Externalhit
    Browser::Bot.bots["coolbot"] = "Cool Bot"

    assert Browser.new("externalhit").bot?
    assert_equal "Cool Bot", Browser.new("coolbot").bot.name
  ensure
    Browser::Bot.matchers.delete(Externalhit)
    Browser::Bot.bots.delete("coolbot")
  end

  test "fails version checks in a ractor until rubygems#9977" do
    skip_without_ractors

    error = assert_raises(Ractor::RemoteError) do
      in_ractor(ANDROID) do |ua|
        Thread.current.report_on_exception = false
        Browser.new(ua).chrome?(">= 100")
      end
    end

    assert_instance_of Ractor::IsolationError, error.cause
    assert_match(/Gem::Version/, error.cause.message)
  end

  test "names macOS with the default copy" do
    skip_without_ractors
    skip "Gem::Version is not Ractor safe, see rubygems#9977"

    assert_equal "macOS", in_ractor(MAC) {|ua| Browser.new(ua).platform.name }
  end

  test "builds separate default copies outside the main ractor" do
    main = Browser::REGISTRIES.transform_values(&:call)

    as_non_main_ractor do
      Browser::REGISTRIES.each do |key, registry|
        copy = registry.call

        refute_same main.fetch(key), copy, key
        assert_same copy, registry.call, key
      end
    end
  end

  test "refuses to take the snapshot outside the main ractor" do
    as_non_main_ractor do
      assert_raises(Browser::Error) { Browser.make_ractor_shareable! }
    end

    refute_predicate Browser::Bot.bots, :frozen?
  end

  test "exposes root as a frozen path" do
    assert_predicate Browser.root, :frozen?
    assert_same Browser.root, Browser.root
  end

  test "builds default matchers and rules" do
    assert_includes Browser.default_matchers, Browser::Chrome
    assert_includes Browser::Device.default_matchers, Browser::Device::Samsung
    assert_includes Browser::Platform.default_matchers, Browser::Platform::Mac
    assert_includes Browser::Meta.default_rules, Browser::Meta::Webkit
    refute_same Browser.default_matchers, Browser.default_matchers
  end

  private def snapshot_of(ua)
    browser = Browser.new(ua)

    [
      browser.name, browser.version, browser.platform.id,
      browser.device.name, browser.bot?, browser.meta, browser.to_s
    ]
  end
end
