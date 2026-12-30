require "minitest/autorun"
require "tmpdir"
require "fastlane"
require_relative "../lib/release_config"
require_relative "../lib/ios_profile"

class IOSProfileTest < Minitest::Test
  def self.profile
    { "Name" => "Test AppStore", "UUID" => "test-uuid", "TeamIdentifier" => ["TESTTEAM01"],
      "ApplicationIdentifierPrefix" => ["TESTTEAM01"], "ExpirationDate" => Time.utc(2099),
      "Platform" => ["iOS"], "Entitlements" => {
        "application-identifier" => "TESTTEAM01.org.example.tentacle",
        "get-task-allow" => false, "beta-reports-active" => true
      } }
  end

  def validate(profile)
    TentacleRelease::IOSProfile.validate!(profile, team: "TESTTEAM01", bundle_id: "org.example.tentacle")
  end

  def test_appstore_profile_is_accepted
    assert_equal "test-uuid", validate(self.class.profile)
  end

  def test_expired_wrong_team_and_device_profiles_are_rejected
    [{ "ExpirationDate" => Time.utc(2020) }, { "TeamIdentifier" => ["OTHER"] },
     { "ProvisionedDevices" => ["test-device"] }, { "ProvisionsAllDevices" => true }].each do |changes|
      assert_raises(ArgumentError) { validate(self.class.profile.merge(changes)) }
    end
  end

  def test_wrong_bundle_id_and_development_profiles_are_rejected
    [{ "application-identifier" => "TESTTEAM01.other.app" }, { "get-task-allow" => true }].each do |changes|
      profile = self.class.profile
      profile["Entitlements"].merge!(changes)
      assert_raises(ArgumentError) { validate(profile) }
    end
  end
end

class ReleaseConfigTest < Minitest::Test
  def with_versions(platform, marketing_version: "1.0.0", build_number: "7")
    Dir.mktmpdir("tentacle-versions") do |dir|
      path = File.join(dir, "#{platform}.xcconfig")
      File.write(path, "// test\nMARKETING_VERSION = #{marketing_version}\nCURRENT_PROJECT_VERSION = #{build_number}\n")
      yield TentacleRelease::VersionConfig.new(platform, path: path), path
    end
  end

  def test_default_version_files_are_platform_specific
    assert_equal File.join(TentacleRelease::ROOT, "Config/Tentacle-iOS.xcconfig"),
                 TentacleRelease::VersionConfig.new(:ios).path
    assert_equal File.join(TentacleRelease::ROOT, "Config/Tentacle-macOS.xcconfig"),
                 TentacleRelease::VersionConfig.new(:mac).path
  end

  def test_beta_defaults_and_beijing_time_on_utc_runner
    with_versions(:ios, build_number: "7") do |versions|
      config = TentacleRelease::Config.new(:ios, :beta, {}, now: Time.utc(2026, 11, 30, 11, 17), versions: versions)
      assert_equal "99.0.0", config.version
      assert_equal "2611301917", config.build
      refute config.upload
    end
  end

  def test_desktop_defaults_to_a_beijing_timestamp_without_touching_the_version_file
    with_versions(:mac, marketing_version: "0.1.0", build_number: "4") do |versions|
      config = TentacleRelease::Config.new(:mac, :release, {}, arch: "arm64", now: Time.utc(2026, 11, 30, 11, 17),
                                           versions: versions, timestamp_build: true)
      assert_equal "0.1.0", config.version
      assert_equal "2611301917", config.build
      refute config.persist_versions!
      assert_equal "4", TentacleRelease::VersionConfig.new(:mac, path: versions.path).build_number
    end
  end

  def test_desktop_explicit_build_overrides_the_timestamp
    with_versions(:mac, build_number: "4") do |versions|
      config = TentacleRelease::Config.new(:mac, :release, { build: "42" }, arch: "arm64",
                                           now: Time.utc(2026, 11, 30, 11, 17),
                                           versions: versions, timestamp_build: true)
      assert_equal "42", config.build
    end
  end

  def test_release_defaults_come_from_the_platform_version_file
    { ios: "1.0.0", mac: "0.1.0" }.each do |platform, marketing_version|
      with_versions(platform, marketing_version: marketing_version, build_number: "4") do |versions|
        config = TentacleRelease::Config.new(platform, :release, {}, arch: "arm64", versions: versions)
        assert_equal marketing_version, config.version
        assert_equal "4", config.build
      end
    end
  end

  def test_release_lane_build_auto_increments_the_stored_number
    with_versions(:ios, build_number: "7") do |versions|
      config = TentacleRelease::Config.new(:ios, :release, {}, versions: versions, increment_build: true)
      assert_equal "8", config.build
      assert config.persist_versions!
      assert_equal "8", TentacleRelease::VersionConfig.new(:ios, path: versions.path).build_number
    end
  end

  def test_explicit_version_and_build_override_the_increment
    with_versions(:ios, build_number: "7") do |versions|
      config = TentacleRelease::Config.new(:ios, :release, { version: "2.0.0", build: "42.1" },
                                           versions: versions, increment_build: true)
      assert_equal "2.0.0", config.version
      assert_equal "42.1", config.build
      config.persist_versions!
      stored = TentacleRelease::VersionConfig.new(:ios, path: versions.path)
      assert_equal "2.0.0", stored.marketing_version
      assert_equal "42.1", stored.build_number
      assert_equal "43", TentacleRelease::Config.new(:ios, :release, {}, versions: stored, increment_build: true).build
    end
  end

  def test_explicit_lower_build_never_rolls_the_stored_number_back
    with_versions(:mac, build_number: "10") do |versions|
      config = TentacleRelease::Config.new(:mac, :release, { build: "5" }, arch: "arm64",
                                           versions: versions, increment_build: true)
      assert_equal "5", config.build
      config.persist_versions!
      assert_equal "10", TentacleRelease::VersionConfig.new(:mac, path: versions.path).build_number
    end
  end

  def test_beta_and_desktop_do_not_write_versions
    with_versions(:ios, build_number: "7") do |versions|
      config = TentacleRelease::Config.new(:ios, :beta, {}, versions: versions)
      refute config.persist_versions!
      assert_equal "7", TentacleRelease::VersionConfig.new(:ios, path: versions.path).build_number
    end
  end

  def test_overrides_for_every_public_lane
    [[:ios, :beta], [:ios, :release], [:mac, :release]].each do |platform, channel|
      with_versions(platform) do |versions|
        config = TentacleRelease::Config.new(platform, channel, { version: "1.2.3", build: "42.1", upload: "false" },
                                             versions: versions)
        assert_equal "1.2.3", config.version
        assert_equal "42.1", config.build
        refute config.upload
      end
    end
  end

  def test_invalid_inputs_are_rejected_before_building
    with_versions(:ios) do |versions|
      [{ version: "1.0; touch /tmp/no" }, { build: "../1" }, { build: "0" },
       { upload: "no" }, { dry_run: "maybe" }, { buidl: "123" }].each do |options|
        assert_raises(ArgumentError) { TentacleRelease::Config.new(:ios, :release, options, versions: versions) }
      end
    end
  end

  def test_signing_identity_remains_one_shell_argument
    with_versions(:mac) do |versions|
      config = TentacleRelease::Config.new(:mac, :release, {}, arch: "arm64", versions: versions)
      identity = "Developer ID Application: A Name (TEAM)"
      assert_includes Shellwords.split(config.xcargs("CODE_SIGN_IDENTITY" => identity)), "CODE_SIGN_IDENTITY=#{identity}"
    end
  end

  def test_architectures_have_distinct_artifacts_and_tags
    with_versions(:mac) do |versions|
      configs = %w[arm64 x86_64 universal].map do |arch|
        TentacleRelease::Config.new(:mac, :release, { build: "42", arch: arch }, versions: versions)
      end
      assert_equal %w[macOS-v1.0.0-arm64 macOS-v1.0.0-x86_64 macOS-v1.0.0-universal], configs.map(&:tag)
      assert_equal 3, configs.map(&:output_dir).uniq.length
      assert_equal ["arm64", "x86_64", "arm64 x86_64"], configs.map(&:xcode_archs)
    end
  end

  def test_mac_arch_option_supports_aliases_and_rejects_invalid_values
    with_versions(:mac) do |mac_versions|
      %w[universal arm64+x86_64 x86_64+arm64].each do |value|
        config = TentacleRelease::Config.new(:mac, :release, { arch: value }, versions: mac_versions)
        assert_equal "universal", config.arch
        assert_equal "arm64 x86_64", config.xcode_archs
        assert_equal %w[arm64 x86_64], config.binary_archs
      end
      assert_raises(ArgumentError) { TentacleRelease::Config.new(:mac, :release, { arch: "ppc64" }, versions: mac_versions) }
    end
    with_versions(:ios) do |ios_versions|
      assert_raises(ArgumentError) { TentacleRelease::Config.new(:ios, :release, { arch: "arm64" }, versions: ios_versions) }
    end
  end

  def test_unnotarized_mac_cannot_be_published
    with_versions(:mac) do |versions|
      assert_raises(ArgumentError) { TentacleRelease::Config.new(:mac, :release, { notarize: false }, versions: versions) }
      assert_raises(ArgumentError) { TentacleRelease::Config.new(:mac, :release, { notarize: false, upload: false }, versions: versions) }
    end
  end
end

# Execute the real Fastfile with external tools/services replaced. No credentials,
# signing, network calls or application builds are performed by these tests.
class LaneHarness
  UI = Module.new do
    def self.message(*) = nil
    def self.success(*) = nil
    def self.user_error!(message) = raise(message)
  end
  attr_reader :calls
  attr_accessor :notary_status, :release_result, :fail_verification

  def initialize(output)
    @output, @calls, @lanes = output, [], {}
    @notary_status = "Accepted"
    @release_result = { "id" => 123, "html_url" => "https://github.com/example/app/releases/tag/test" }
    instance_eval(File.read(File.expand_path("../Fastfile", __dir__)), File.expand_path("../Fastfile", __dir__))
  end

  def skip_docs; end
  def default_platform(*); end
  def desc(*); end
  def platform(name)
    @platform = name
    yield
  end
  def lane(name, &block) = @lanes[[@platform, name]] = block
  alias private_lane lane

  def run(platform, lane, options = {})
    @platform = platform
    @lanes.fetch([platform, lane]).call(options)
  end

  def build_options(config, scheme)
    { scheme: scheme, output_directory: @output }
  end

  def method_missing(name, *args, **kwargs)
    return @lanes[[@platform, name]].call(args.first) if @lanes.key?([@platform, name])
    @calls << [name, args, kwargs]
    case name
    when :app_store_connect_api_key then {}
    when :build_app then File.join(@output, "Tentacle.ipa")
    when :build_mac_app
      FileUtils.mkdir_p(File.join(@output, "Tentacle.app"))
      File.join(@output, "Tentacle.app")
    when :set_github_release then release_result
    when :sh
      return JSON.generate(status: notary_status) if args[1] == "notarytool"
      File.write(args.last, "test image") if args[2] == "create" && args[1].end_with?("mac-dmg.py")
      raise "Gatekeeper rejected installer" if fail_verification && args[2] == "verify"
      "test-commit"
    end
  end
end

class ReleaseLaneTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("tentacle-release-test")
    @env = ENV.to_h
    ENV.delete("IOS_PROVISIONING_PROFILE_PATH")
    ENV.delete("IOS_APP_STORE_ID")
    ENV.delete("ASC_PROVIDER_PUBLIC_ID")
    ENV.update("APPLE_TEAM_ID" => "TESTTEAM01", "TENTACLE_BUNDLE_ID" => "org.example.tentacle",
               "GITHUB_RELEASE_REPOSITORY" => "example/app",
               "MAC_SIGNING_IDENTITY" => "Developer ID Application: Test (TEAM)",
               "NOTARY_KEYCHAIN_PROFILE" => "test", "GITHUB_TOKEN" => "test",
               "ASC_KEY_ID" => "test", "ASC_ISSUER_ID" => "test", "ASC_KEY_FILE" => __FILE__)
    ios_versions = File.join(@dir, "ios.xcconfig")
    mac_versions = File.join(@dir, "mac.xcconfig")
    File.write(ios_versions, "MARKETING_VERSION = 1.0.0\nCURRENT_PROJECT_VERSION = 2\n")
    File.write(mac_versions, "MARKETING_VERSION = 0.1.0\nCURRENT_PROJECT_VERSION = 1\n")
    @versions = {
      ios: TentacleRelease::VersionConfig.new(:ios, path: ios_versions),
      mac: TentacleRelease::VersionConfig.new(:mac, path: mac_versions)
    }
    @lane = LaneHarness.new(@dir)
    # Override only artifact paths; keep the real version/options logic.
    dir = @dir
    versions = @versions
    @lane.define_singleton_method(:release_config) do |platform, channel, options, increment_build: false, timestamp_build: false|
      config = TentacleRelease::Config.new(platform, channel, options,
                                           versions: versions.fetch(platform),
                                           increment_build: increment_build,
                                           timestamp_build: timestamp_build)
      config.define_singleton_method(:output_dir) { dir }
      config
    end
  end

  def teardown
    ENV.replace(@env)
    FileUtils.remove_entry(@dir)
  end

  def test_dry_runs_have_no_external_side_effects
    [[:ios, :beta], [:ios, :release], [:mac, :release], [:mac, :desktop]].each do |platform, lane|
      @lane.run(platform, lane, dry_run: true)
    end
    assert_empty @lane.calls
  end

  def test_release_lanes_auto_increment_and_record_the_new_build
    @lane.run(:ios, :release, upload: false)
    assert_equal "3", @versions[:ios].build_number
    build = @lane.calls.find { |call| call[0] == :build_app }[2]
    assert_includes Shellwords.split(build[:xcargs]), "CURRENT_PROJECT_VERSION=3"

    @lane.calls.clear
    @lane.run(:mac, :release, upload: false)
    assert_equal "2", @versions[:mac].build_number
    build = @lane.calls.find { |call| call[0] == :build_mac_app }[2]
    assert_includes Shellwords.split(build[:xcargs]), "CURRENT_PROJECT_VERSION=2"
  end

  def test_explicit_build_is_used_and_recorded
    @lane.run(:ios, :release, build: "25", upload: false)
    build = @lane.calls.find { |call| call[0] == :build_app }[2]
    assert_includes Shellwords.split(build[:xcargs]), "CURRENT_PROJECT_VERSION=25"
    assert_equal "25", @versions[:ios].build_number
  end

  def test_desktop_uses_a_timestamp_and_dry_runs_do_not_advance_the_build
    Dir.mkdir(File.join(@dir, "Desktop"))
    Dir.stub(:home, @dir) { @lane.run(:mac, :desktop, arch: "arm64") }
    assert_equal "1", @versions[:mac].build_number
    build = @lane.calls.find { |call| call[0] == :build_mac_app }[2]
    project_version = Shellwords.split(build[:xcargs]).find { |arg| arg.start_with?("CURRENT_PROJECT_VERSION=") }
    assert_match(/\ACURRENT_PROJECT_VERSION=\d{10}\z/, project_version)
    assert_match(/\A\d{10}\z/, File.basename(Dir[File.join(@dir, "*.dmg")].first)[/\d{10}/])

    @lane.calls.clear
    @lane.run(:ios, :release, dry_run: true)
    assert_empty @lane.calls
    assert_equal "2", @versions[:ios].build_number
  end

  def test_ios_local_build_preserves_build_and_skips_upload
    @lane.run(:ios, :beta, build: "2611301917", upload: false)
    build = @lane.calls.find { |call| call[0] == :build_app }[2]
    assert_includes Shellwords.split(build[:xcargs]), "CURRENT_PROJECT_VERSION=2611301917"
    assert_equal false, build[:export_options][:manageAppVersionAndBuildNumber]
    refute @lane.calls.any? { |call| call[0].to_s.start_with?("upload_") }
  end

  def test_tailscale_build_script_validates_cache_before_ios_and_mac_archives
    @lane.run(:ios, :beta, upload: false)
    ios_sh_idx = @lane.calls.index { |call| call[0] == :sh && call[1].first.end_with?("scripts/tailscale-kit-build.sh") }
    ios_build_idx = @lane.calls.index { |call| call[0] == :build_app }
    refute_nil ios_sh_idx
    assert_operator ios_sh_idx, :<, ios_build_idx

    @lane.calls.clear
    @lane.run(:mac, :release, upload: false)
    mac_sh = @lane.calls.find { |call| call[0] == :sh && call[1].first.end_with?("scripts/tailscale-kit-build.sh") }
    mac_sh_idx = @lane.calls.index(mac_sh)
    mac_build_idx = @lane.calls.index { |call| call[0] == :build_mac_app }
    refute_nil mac_sh
    assert_includes mac_sh[1], "--mac-arch"
    assert_includes mac_sh[1], RbConfig::CONFIG["host_cpu"] == "x86_64" ? "x86_64" : "arm64"
    assert_operator mac_sh_idx, :<, mac_build_idx
  end

  def test_upload_requires_explicit_destination
    ENV.delete("GITHUB_RELEASE_REPOSITORY")
    error = assert_raises(RuntimeError) { @lane.run(:mac, :release, upload: true) }
    assert_includes error.message, "GITHUB_RELEASE_REPOSITORY"
    assert_empty @lane.calls
  end

  def test_default_builds_do_not_upload
    ENV.delete("GITHUB_RELEASE_REPOSITORY")
    ENV.delete("GITHUB_TOKEN")
    @lane.run(:mac, :release)
    @lane.run(:ios, :beta)
    @lane.run(:ios, :release)
    refute @lane.calls.any? { |call| [:set_github_release, :github_api, :upload_to_app_store, :upload_to_testflight].include?(call[0]) }
  end

  def test_ios_upload_destinations_and_no_review_submission
    @lane.run(:ios, :beta, upload: true)
    assert @lane.calls.any? { |call| call[0] == :upload_to_testflight }
    @lane.run(:ios, :release, upload: true, version: "1.2.3")
    upload = @lane.calls.find { |call| call[0] == :upload_to_app_store }[2]
    assert_equal false, upload[:submit_for_review]
    assert_equal false, upload[:automatic_release]
  end

  def test_ios_manual_signing_uses_same_profile_for_archive_and_export
    ENV["IOS_PROVISIONING_PROFILE_PATH"] = __FILE__
    FastlaneCore::ProvisioningProfile.stub(:parse, IOSProfileTest.profile) do
      [:beta, :release].each { |lane| @lane.run(:ios, lane, upload: false) }
    end
    builds = @lane.calls.select { |call| call[0] == :build_app }
    assert_equal 2, builds.length
    builds.each do |call|
      build = call[2]
      assert_includes Shellwords.split(build[:xcargs]), "TENTACLE_IOS_PROFILE=test-uuid"
      assert_includes Shellwords.split(build[:xcargs]), "TENTACLE_CODE_SIGN_STYLE=Manual"
      refute Shellwords.split(build[:xcargs]).any? { |arg| arg.start_with?("PROVISIONING_PROFILE_SPECIFIER=", "CODE_SIGN_STYLE=", "CODE_SIGN_IDENTITY=") }
      assert_equal "manual", build[:export_options][:signingStyle]
      assert_equal({ "org.example.tentacle" => "test-uuid" }, build[:export_options][:provisioningProfiles])
      refute_includes build[:xcargs], "-allowProvisioningUpdates"
    end
    assert @lane.calls.any? { |call| call[0] == :install_provisioning_profile }
  end

  def use_apple_upload
    %w[ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_FILE].each { |key| ENV[key] = "" }
    ENV.update("FASTLANE_USER" => "test@example.invalid",
               "FASTLANE_APPLE_APPLICATION_SPECIFIC_PASSWORD" => "test-password",
               "IOS_APP_STORE_ID" => "123456789", "ASC_PROVIDER_PUBLIC_ID" => "test-provider")
  end

  def test_apple_password_upload_for_both_ios_lanes_without_api_key_or_web_login
    use_apple_upload
    [:beta, :release].each { |lane| @lane.run(:ios, lane, upload: true) }
    uploads = @lane.calls.select { |call| call[0] == :upload_to_testflight }
    assert_equal 2, uploads.length
    uploads.each do |call|
      options = call[2]
      assert_equal "test@example.invalid", options[:username]
      assert_equal "123456789", options[:apple_id]
      assert_equal "test-provider", options[:provider_public_id]
      assert options[:skip_waiting_for_build_processing]
      assert options[:skip_submission]
      refute options.key?(:api_key)
      refute options.key?(:password)
    end
    refute @lane.calls.any? { |call| [:app_store_connect_api_key, :upload_to_app_store].include?(call[0]) }
  end

  def test_missing_numeric_app_id_fails_before_build
    use_apple_upload
    ENV["IOS_APP_STORE_ID"] = "org.example.tentacle"
    error = assert_raises(RuntimeError) { @lane.run(:ios, :beta, upload: true) }
    assert_includes error.message, "IOS_APP_STORE_ID"
    refute @lane.calls.any? { |call| call[0] == :build_app }
  end

  def test_partial_api_key_configuration_does_not_silently_fall_back
    use_apple_upload
    ENV["ASC_KEY_ID"] = "partial"
    error = assert_raises(RuntimeError) { @lane.run(:ios, :beta, upload: true) }
    assert_includes error.message, "ASC_KEY_FILE"
    refute @lane.calls.any? { |call| call[0] == :build_app }
  end

  def test_complete_api_key_takes_precedence_over_apple_password
    ENV.update("FASTLANE_USER" => "test@example.invalid", "IOS_APP_STORE_ID" => "123456789")
    @lane.run(:ios, :beta, upload: true)
    upload = @lane.calls.find { |call| call[0] == :upload_to_testflight }[2]
    assert upload.key?(:api_key)
    refute upload.key?(:username)
  end

  def test_failed_notarization_never_publishes
    @lane.notary_status = "Invalid"
    assert_raises(RuntimeError) { @lane.run(:mac, :release, upload: true) }
    refute @lane.calls.any? { |call| [:set_github_release, :github_api].include?(call[0]) }
    refute @lane.calls.any? { |call| call[1][1] == "stapler" }
  end

  def test_mac_signs_notarizes_staples_and_verifies_the_same_dmg_before_publication
    @lane.run(:mac, :release, upload: true)
    commands = @lane.calls.select { |call| call[0] == :sh }.map { |call| call[1] }
    submit = commands.find { |args| args[1..2] == ["notarytool", "submit"] }
    image = submit.fetch(3)
    assert image.end_with?(".dmg")
    sequence = [
      commands.index { |args| args[2] == "create" && args.last == image },
      commands.index { |args| args[1] == "--sign" && args.last == image },
      commands.index(submit),
      commands.index(["xcrun", "stapler", "staple", image]),
      commands.index(["xcrun", "stapler", "validate", image]),
      commands.index { |args| args[2..3] == ["verify", image] }
    ]
    refute_includes sequence, nil
    assert_equal sequence.sort, sequence
    draft = @lane.calls.find { |call| call[0] == :set_github_release }[2]
    assert draft[:is_draft]
    assert_equal 2, draft[:upload_assets].length
    dmg, checksum = draft[:upload_assets]
    assert_equal File.basename(image), File.basename(dmg)
    assert_equal "#{Digest::SHA256.file(dmg).hexdigest}  #{File.basename(dmg)}\n", File.read(checksum)
    assert_equal :github_api, @lane.calls.last[0]
    assert_equal({ draft: false }, @lane.calls.last[2][:body])
  end

  def test_local_mac_still_notarizes_but_does_not_publish
    @lane.run(:mac, :release, upload: false)
    assert @lane.calls.any? { |call| call[1][1] == "notarytool" }
    refute @lane.calls.any? { |call| [:set_github_release, :github_api].include?(call[0]) }
  end

  def test_existing_release_is_not_overwritten
    @lane.release_result = nil
    assert_raises(RuntimeError) { @lane.run(:mac, :release, upload: true) }
    refute @lane.calls.any? { |call| call[0] == :github_api }
  end

  def test_mac_signing_uses_developer_id
    @lane.run(:mac, :release, upload: false)
    build = @lane.calls.find { |call| call[0] == :build_mac_app }[2]
    args = Shellwords.split(build[:xcargs])
    assert_includes args, "TENTACLE_CODE_SIGN_IDENTITY=Developer ID Application: Test (TEAM)"
    assert_includes args, "TENTACLE_CODE_SIGN_STYLE=Manual"
    assert_includes args, "ONLY_ACTIVE_ARCH=NO"
    refute args.any? { |arg| arg.start_with?("CODE_SIGN_STYLE=", "CODE_SIGN_IDENTITY=", "OTHER_CODE_SIGN_FLAGS=") }

    verified_helpers = @lane.calls
      .select { |call| call[0] == :sh && call[1][0..3] == ["/usr/bin/codesign", "--verify", "--strict", "--verbose=2"] }
      .map { |call| call[1].last }
    assert_equal %w[tentacle-host tentacle-pty-host tentacle-power].map { |name| File.join(@dir, "Tentacle.app/Contents/Helpers", name) },
                 verified_helpers
  end

  def test_mac_arch_option_propagates_to_tailscale_xcode_and_dmg_verification
    [
      ["arm64", "arm64", "arm64"],
      ["x86_64", "x86_64", "x86_64"],
      ["arm64+x86_64", "universal", "arm64 x86_64"],
      ["universal", "universal", "arm64 x86_64"]
    ].each do |input_arch, expected_arch, expected_xcode_archs|
      @lane.calls.clear
      dmg = @lane.run(:mac, :release, build: "42", arch: input_arch, upload: false)
      assert dmg.end_with?("-#{expected_arch}.dmg"), "expected #{dmg} to end with -#{expected_arch}.dmg"
      ts_sh = @lane.calls.find { |call| call[0] == :sh && call[1].first.end_with?("scripts/tailscale-kit-build.sh") }
      assert_equal ["--mac-arch", expected_arch], ts_sh[1].last(2)
      build = @lane.calls.find { |call| call[0] == :build_mac_app }[2]
      args = Shellwords.split(build[:xcargs])
      assert_includes args, "ARCHS=#{expected_xcode_archs}"
      assert_includes args, "ONLY_ACTIVE_ARCH=NO"
      verify = @lane.calls.find { |call| call[0] == :sh && call[1][2] == "verify" }
      assert_equal ["--bundle-id", "org.example.tentacle"], verify[1][-4, 2]
      assert_equal ["--arch", expected_arch], verify[1].last(2)
    end
  end

  def test_desktop_delivers_verified_image_without_github
    desktop = File.join(@dir, "Desktop")
    Dir.mkdir(desktop)
    Dir.stub(:home, @dir) { @lane.run(:mac, :desktop, build: "42", arch: "arm64+x86_64") }
    images = Dir[File.join(desktop, "*.dmg")]
    assert_equal 1, images.size
    assert images.first.end_with?("-universal.dmg")
    assert FileUtils.compare_file(images.first, File.join(@dir, File.basename(images.first)))
    refute @lane.calls.any? { |call| [:set_github_release, :github_api].include?(call[0]) }
  end

  def test_gatekeeper_failure_blocks_both_outputs
    @lane.fail_verification = true
    Dir.stub(:home, @dir) do
      assert_raises(RuntimeError) { @lane.run(:mac, :desktop) }
      assert_raises(RuntimeError) { @lane.run(:mac, :release, upload: true) }
    end
    assert_empty Dir[File.join(@dir, "**", "*.dmg")]
    refute @lane.calls.any? { |call| [:set_github_release, :github_api].include?(call[0]) }
  end
end
