import Foundation

/// Pages of the BerryDB website the app links to. `webapp/deploy/nginx.conf`
/// serves `/docs` and `/privacy` from `docs.html` and `privacy.html`.
public enum BerryLinks {
    public static let documentation = URL(string: "https://db.berryhub.app/docs")!
    public static let privacyPolicy = URL(string: "https://db.berryhub.app/privacy")!
    /// The third-party notices beside the sources, for a build that does not
    /// carry its own.
    public static let thirdPartyNotices = URL(string: "https://github.com/berry-apps/berrydb-desktop/blob/main/THIRD-PARTY-NOTICES.md")!
}
