import Foundation

/// What the rail says about the connection to the page in view.
enum SiteSecurity: Equatable {
    /// The page came over HTTPS with a certificate the system trusts, and so did everything on it.
    case secure
    /// The page came over plain HTTP, mixes in content that didn't come over HTTPS, or rests on a certificate the
    /// user let through, which can't confirm it's the real site.
    case notSecure
    /// Nothing to say: no page, pob's own error page, or a page that isn't from the web, like about:, file: or data:.
    case none

    init(url: URL?, hasOnlySecureContent: Bool, certificateWasAllowed: Bool, isErrorPage: Bool) {
        guard let url, !isErrorPage else {
            self = .none
            return
        }
        switch url.scheme?.lowercased() {
        case "https": self = hasOnlySecureContent && !certificateWasAllowed ? .secure : .notSecure
        case "http": self = .notSecure
        default: self = .none
        }
    }
}
