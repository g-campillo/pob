import Foundation
import Testing
import WebKit
@testable import pob

@Suite struct SiteSecurityTests {
    let page = URL(string: "https://example.com/")!

    // MARK: The state

    @Test func anHTTPSPageWithOnlySecureContentIsSecure() {
        #expect(SiteSecurity(url: page, hasOnlySecureContent: true, certificateWasAllowed: false, isErrorPage: false) == .secure)
    }
    @Test func insecureContentOnAnHTTPSPageIsNotSecure() {
        #expect(SiteSecurity(url: page, hasOnlySecureContent: false, certificateWasAllowed: false, isErrorPage: false) == .notSecure)
    }
    @Test func aCertificateTheUserAllowedIsNotSecure() {
        #expect(SiteSecurity(url: page, hasOnlySecureContent: true, certificateWasAllowed: true, isErrorPage: false) == .notSecure)
    }
    @Test func plainHTTPIsNotSecure() {
        let http = URL(string: "http://example.com/")!
        #expect(SiteSecurity(url: http, hasOnlySecureContent: true, certificateWasAllowed: false, isErrorPage: false) == .notSecure)
        #expect(SiteSecurity(url: http, hasOnlySecureContent: false, certificateWasAllowed: false, isErrorPage: false) == .notSecure)
    }
    @Test func noPageSaysNothing() {
        #expect(SiteSecurity(url: nil, hasOnlySecureContent: false, certificateWasAllowed: false, isErrorPage: false) == .none)
    }
    @Test func pobsErrorPageSaysNothing() {
        let http = URL(string: "http://example.com/")!
        #expect(SiteSecurity(url: page, hasOnlySecureContent: true, certificateWasAllowed: false, isErrorPage: true) == .none)
        #expect(SiteSecurity(url: http, hasOnlySecureContent: false, certificateWasAllowed: false, isErrorPage: true) == .none)
    }
    @Test(arguments: ["about:blank", "file:///tmp/a.html", "data:text/html,x", "blob:https://example.com/1"])
    func aPageThatIsntFromTheWebSaysNothing(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(SiteSecurity(url: url, hasOnlySecureContent: true, certificateWasAllowed: false, isErrorPage: false) == .none)
    }
    @Test func theSchemeIsReadWhateverItsCase() {
        let upper = URL(string: "HTTPS://example.com/")!
        #expect(SiteSecurity(url: upper, hasOnlySecureContent: true, certificateWasAllowed: false, isErrorPage: false) == .secure)
    }

    // MARK: A real tab

    @Test func aFreshTabSaysNothing() {
        #expect(Tab(profile: .temporary()).security == .none)
    }
    @Test(.timeLimit(.minutes(1))) func aRealHTTPSPageIsSecure() async {
        let tab = await tabWith(html: "<p>x</p>")
        #expect(tab.security == .secure)
    }
    @Test(.timeLimit(.minutes(1))) func aRealHTTPPageIsNotSecure() async {
        let tab = Tab(profile: .temporary())
        await finishLoading(tab) { tab.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "http://localhost/")) }
        #expect(tab.security == .notSecure)
    }
    @Test(.timeLimit(.minutes(1))) func aHostWhoseCertificateWasAllowedIsNotSecure() async {
        let tab = Tab(profile: .temporary())
        tab.profile.siteSettings["dev.example"].allowsInvalidCertificate = true
        await finishLoading(tab) {
            tab.webView.loadSimulatedRequest(URLRequest(url: URL(string: "https://dev.example/")!), responseHTML: "<p>x</p>")
        }
        #expect(tab.security == .notSecure)
    }
    @Test(.timeLimit(.minutes(1))) func theBlankPageSaysNothing() async {
        let tab = Tab(profile: .temporary())
        await finishLoading(tab) { tab.load(.url(URL(string: "about:blank")!)) }
        #expect(tab.security == .none)
    }
    @Test(.timeLimit(.minutes(1))) func theErrorPageSaysNothing() async {
        let tab = Tab(profile: .temporary())
        let error = URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://localhost:1/")!])
        await finishLoading(tab) { tab.webView(tab.webView, didFailProvisionalNavigation: nil, withError: error) }
        #expect(tab.isShowingErrorPage)
        #expect(tab.security == .none)
    }
    @Test func aCommitTellsTheWindow() {
        let tab = Tab(profile: .temporary())
        var calls = 0
        tab.onStateChange = { calls += 1 }
        tab.webView(tab.webView, didCommit: nil)
        #expect(calls > 0)
    }
}
