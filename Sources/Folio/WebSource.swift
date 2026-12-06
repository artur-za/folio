import Foundation
import UniformTypeIdentifiers

/// The containing document and the image resource have distinct roles, even on the same host.
struct WebSource: Equatable {
    let pageURL: URL?
    let imageURL: URL?
    let pageTitle: String?

    init(pageURL: URL? = nil, imageURL: URL? = nil, pageTitle: String? = nil) {
        let image = Self.webURL(imageURL?.absoluteString)
        let page = Self.webURL(pageURL?.absoluteString)
        self.imageURL = image ?? page.flatMap { Self.isImageAddress($0) ? $0 : nil }
        self.pageURL = page.flatMap { Self.sameResource($0, image) || Self.isImageAddress($0) ? nil : $0 }
        let title = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if self.pageURL != nil, let title, !title.isEmpty {
            self.pageTitle = String(title.prefix(1000))
        } else {
            self.pageTitle = nil
        }
    }

    static func webURL(_ string: String?, relativeTo base: URL? = nil) -> URL? {
        guard let value = string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.utf8.count <= 16_384,
              let url = URL(string: value, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func sameResource(_ lhs: URL, _ rhs: URL?) -> Bool {
        guard let rhs else { return false }
        func withoutFragment(_ url: URL) -> URL? {
            var c = URLComponents(url: url, resolvingAgainstBaseURL: true)
            c?.fragment = nil
            return c?.url
        }
        return withoutFragment(lhs) == withoutFragment(rhs)
    }

    static func isImageAddress(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }

    /// Keep a known source when an unattributed copy is pasted later. A title always belongs to its own page.
    func enrich(_ item: inout LibraryItem) {
        if item.sourcePageURL == nil {
            item.sourcePageURL = pageURL
            item.sourcePageTitle = pageTitle
        } else if let pageURL, Self.sameResource(pageURL, item.sourcePageURL), item.sourcePageTitle == nil {
            item.sourcePageTitle = pageTitle
        }
        if item.sourceImageURL == nil,
           item.sourcePageURL == nil || pageURL == nil || pageURL == item.sourcePageURL {
            item.sourceImageURL = imageURL
        }
    }

    static let chromiumPage = "org.chromium.source-url"
    static let chromiumHTML = "org.chromium.image-html"
    static let archiveType = "com.apple.webarchive"
    static let urlName = "public.url-name"

    /// Read inert clipboard markup. Never render HTML or fetch any embedded resource.
    init(browserPage: String?, html: Data?, archive: Data?, offeredURL: URL?, offeredTitle: String?) {
        var page = Self.webURL(browserPage)
        var markup = html
        var image: URL?
        var title: String?
        if let archive,
           let plist = (try? PropertyListSerialization.propertyList(from: archive, format: nil)) as? [String: Any],
           let main = plist["WebMainResource"] as? [String: Any] {
            let resource = Self.webURL(main["WebResourceURL"] as? String)
            let mime = (main["WebResourceMIMEType"] as? String)?.lowercased() ?? ""
            if mime.hasPrefix("image/") { image = resource }
            if mime == "text/html" {
                page = page ?? resource
                markup = markup ?? (main["WebResourceData"] as? Data)
            }
        }
        if let markup, markup.count <= 2_000_000,
           let doc = try? XMLDocument(data: markup, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]) {
            if let nodes = try? doc.nodes(forXPath: "//img/@src"), nodes.count == 1 {
                image = Self.webURL(nodes[0].stringValue, relativeTo: page) ?? image
            }
            title = (try? doc.nodes(forXPath: "//head/title").first)?.stringValue
        }
        if image == nil, let offeredURL, Self.isImageAddress(offeredURL) { image = offeredURL }
        if let page, Self.sameResource(page, offeredURL), title == nil { title = offeredTitle }
        self.init(pageURL: page, imageURL: image, pageTitle: title)
    }
}
