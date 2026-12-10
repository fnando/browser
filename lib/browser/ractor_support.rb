# frozen_string_literal: true

module Browser
  # Per-Ractor storage needs Ruby 3.4 (Ractor.store_if_absent). Older Rubies
  # keep a single process wide copy.
  RACTOR_AWARE = Object.const_defined?(:Ractor) &&
                 Ractor.respond_to?(:store_if_absent)

  REGISTRIES = {
    browser_matchers: -> { Browser.matchers },
    device_matchers: -> { Device.matchers },
    platform_matchers: -> { Platform.matchers },
    meta_rules: -> { Meta.rules },
    bot_matchers: -> { Bot.matchers },
    bots: -> { Bot.bots },
    bot_exceptions: -> { Bot.bot_exceptions },
    search_engines: -> { Bot.search_engines },
    accept_language_languages: -> { AcceptLanguage.languages },
    samsung_names: -> { Device::Samsung.names }
  }.freeze

  def self.main_ractor?
    !RACTOR_AWARE || Ractor.main?
  end

  # Registry +key+ for the current non-main Ractor: the shared snapshot when
  # Browser.make_ractor_shareable! ran, otherwise a default copy built with
  # the block on first use.
  def self.ractor_registry(key, &block)
    snapshot = @ractor_snapshot
    return snapshot.fetch(key) if snapshot

    Ractor.store_if_absent(:"browser_#{key}", &block)
  end

  # Freezes the registries as they are now (customizations included) and
  # makes them the copy that Ractors created afterwards read. Mutating them
  # from then on raises FrozenError. Custom matchers must be shareable.
  def self.make_ractor_shareable!
    unless main_ractor?
      raise Error, "make_ractor_shareable! must be called from the main Ractor"
    end

    registries = REGISTRIES.transform_values(&:call)

    ensure_shareable(registries)
    @ractor_snapshot = Ractor.make_shareable(registries)
    nil
  end

  # Dry run on copies, so nothing is left half frozen on failure.
  def self.ensure_shareable(registries)
    Ractor.make_shareable(registries, copy: true)
  rescue Ractor::IsolationError, TypeError => error
    raise Error,
          "Registries can't be made shareable (custom matchers must be " \
          "shareable, e.g. a class or module responding to .call, or " \
          "Ractor.shareable_proc): #{error.message}"
  end
  private_class_method :ensure_shareable
end
