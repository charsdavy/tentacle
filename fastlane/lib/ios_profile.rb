require "time"

module TentacleRelease
  module IOSProfile
    def self.validate!(profile, team:, bundle_id:, now: Time.now)
      entitlements = profile.fetch("Entitlements")
      prefix = profile.fetch("ApplicationIdentifierPrefix").first
      raise ArgumentError, "iOS profile Team does not match #{team}" unless profile.fetch("TeamIdentifier").include?(team)
      unless entitlements["application-identifier"] == "#{prefix}.#{bundle_id}"
        raise ArgumentError, "iOS profile Bundle ID does not match #{bundle_id}"
      end
      raise ArgumentError, "iOS profile has expired" unless Time.parse(profile.fetch("ExpirationDate").to_s) > now
      unless profile.fetch("Platform", []).include?("iOS") &&
             entitlements["get-task-allow"] == false && entitlements["beta-reports-active"] == true &&
             !profile.key?("ProvisionedDevices") && !profile["ProvisionsAllDevices"]
        raise ArgumentError, "Use an iOS App Store distribution profile for beta/release"
      end
      profile.fetch("UUID")
    end
  end
end
