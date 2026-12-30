require "fileutils"

module TentacleRelease
  # Per-platform version settings stored in Config/*.xcconfig. XcodeGen wires
  # these files into the targets, so a build-number bump does not require
  # regenerating Tentacle.xcodeproj.
  class VersionConfig
    PLATFORM_FILES = {
      ios: "Tentacle-iOS.xcconfig",
      mac: "Tentacle-macOS.xcconfig"
    }.freeze

    attr_reader :platform, :path

    def initialize(platform, path: nil)
      @platform = platform
      file = PLATFORM_FILES.fetch(platform) { raise ArgumentError, "Unknown platform: #{platform}" }
      @path = path || File.expand_path("../../Config/#{file}", __dir__)
      raise ArgumentError, "Version file does not exist: #{@path}" unless File.file?(@path)
    end

    def marketing_version
      fetch("MARKETING_VERSION")
    end

    def build_number
      fetch("CURRENT_PROJECT_VERSION")
    end

    def write(marketing_version: nil, build_number: nil)
      updates = { "MARKETING_VERSION" => marketing_version,
                  "CURRENT_PROJECT_VERSION" => build_number }.compact
      return if updates.empty?

      lines = File.readlines(path)
      updates.each do |key, value|
        index = lines.index { |line| line.match?(/\A\s*#{Regexp.escape(key)}\s*=/) }
        raise ArgumentError, "#{path} is missing #{key}" unless index

        indent = lines[index][/\A\s*/]
        lines[index] = "#{indent}#{key} = #{value}\n"
      end
      atomic_write(lines.join)
    end

    private

    def fetch(key)
      line = File.readlines(path).find { |candidate| candidate.match?(/\A\s*#{Regexp.escape(key)}\s*=/) }
      raise ArgumentError, "#{path} is missing #{key}" unless line

      value = line.split("=", 2).last.strip
      raise ArgumentError, "#{path} has an empty #{key}" if value.empty?

      value
    end

    def atomic_write(contents)
      temporary = "#{path}.tmp"
      File.write(temporary, contents)
      File.rename(temporary, path)
    ensure
      FileUtils.rm_f(temporary) if temporary && File.exist?(temporary)
    end
  end
end
