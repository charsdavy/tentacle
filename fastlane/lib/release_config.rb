require "shellwords"
require_relative "version_config"

module TentacleRelease
  ROOT = File.expand_path("../..", __dir__)

  class Config
    MAC_ARCH_ALIASES = {
      "arm64" => "arm64",
      "x86_64" => "x86_64",
      "universal" => "universal",
      "arm64+x86_64" => "universal",
      "x86_64+arm64" => "universal"
    }.freeze

    attr_reader :platform, :channel, :version, :build, :arch, :upload, :dry_run, :notarize,
                :increment_build, :timestamp_build

    def initialize(platform, channel, options, now: Time.now, arch: `uname -m`.strip,
                   versions: VersionConfig.new(platform), increment_build: false,
                   timestamp_build: false)
      @platform, @channel = platform, channel
      @versions = versions
      @increment_build = increment_build
      @timestamp_build = timestamp_build
      raise ArgumentError, "increment_build and timestamp_build cannot both be true" if @increment_build && @timestamp_build
      allowed = %i[version build upload dry_run]
      allowed += %i[notarize arch] if platform == :mac
      unknown = options.keys.map(&:to_sym) - allowed
      raise ArgumentError, "Unknown options: #{unknown.join(', ')}" unless unknown.empty?

      @version = (options[:version] || (channel == :beta ? "99.0.0" : versions.marketing_version)).to_s
      @build = effective_build(options, now)
      raise ArgumentError, "version must contain three numeric components, e.g. 1.2.3" unless @version.match?(/\A\d+\.\d+\.\d+\z/)
      raise ArgumentError, "build must contain one to three numeric components" unless @build.match?(/\A\d+(?:\.\d+){0,2}\z/) && @build.split('.').any? { |n| n.to_i.positive? }

      raw_arch = options[:arch].nil? ? arch.to_s.strip : options[:arch].to_s.strip
      if platform == :mac
        @arch = MAC_ARCH_ALIASES[raw_arch]
        unless @arch
          raise ArgumentError, "Unsupported Mac architecture: #{raw_arch} (expected arm64, x86_64, universal, or arm64+x86_64)"
        end
      else
        @arch = raw_arch
      end

      @upload = boolean(options, :upload, false)
      @dry_run = boolean(options, :dry_run, false)
      @notarize = boolean(options, :notarize, true)
      raise ArgumentError, "Mac installers require Apple notarization" if platform == :mac && !@notarize
    end

    # Release lanes record the build they actually shipped so the next
    # auto-increment continues from it. A smaller explicit build (for example
    # to reproduce an older artifact) never rolls the stored value back.
    def persist_versions!
      return false unless increment_build

      @versions.write(marketing_version: version, build_number: higher_build(@versions.build_number, build))
      true
    end

    def xcode_archs
      @arch == "universal" ? "arm64 x86_64" : @arch
    end

    def binary_archs
      @arch == "universal" ? %w[arm64 x86_64] : [@arch]
    end

    def arch_label
      @arch == "universal" ? "universal (arm64 + x86_64)" : @arch
    end

    def boolean(options, key, fallback)
      value = options.fetch(key, fallback).to_s
      raise ArgumentError, "#{key} must be true or false" unless %w[true false].include?(value)
      value == "true"
    end

    def name
      "Tentacle-#{platform}-#{channel}-#{version}-#{build}#{platform == :mac ? "-#{arch}" : ''}"
    end

    def output_dir
      File.join(ROOT, ".build", "releases", name)
    end

    def tag
      "mac-v#{version}-#{build}-#{arch}"
    end

    def xcargs(settings = {})
      { "MARKETING_VERSION" => version, "CURRENT_PROJECT_VERSION" => build }.merge(settings)
        .map { |key, value| "#{key}=#{value}" }.shelljoin
    end

    def summary
      { platform: platform, channel: channel, version: version, build: build,
        increment_build: increment_build, timestamp_build: timestamp_build,
        version_file: @versions.path,
        architecture: platform == :mac ? arch : nil, upload: upload,
        notarize: platform == :mac ? notarize : nil, output: output_dir }
    end

    private

    def effective_build(options, now)
      return options[:build].to_s if options[:build]
      # TestFlight and local desktop builds keep a Beijing-time timestamp;
      # App Store / GitHub releases increment the build stored next to the
      # project.
      return now.getlocal("+08:00").strftime("%y%m%d%H%M") if timestamp_build || channel == :beta
      return (@versions.build_number.to_i + 1).to_s if increment_build

      @versions.build_number
    end

    def higher_build(current, candidate)
      [current, candidate].max_by { |value| value.split(".").map(&:to_i) }
    end
  end
end
