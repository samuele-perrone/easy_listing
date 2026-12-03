import Foundation
import UIKit

/// Client for the Easy Listing backend (Next.js on Vercel).
struct APIClient {
    /// The deployed backend. Overridable in Settings for local development.
    static let defaultBaseURL = "https://easy-listing-chi.vercel.app"

    static var baseURL: URL {
        let stored = UserDefaults.standard.string(forKey: "backendURL") ?? ""
        return URL(string: stored.isEmpty ? defaultBaseURL : stored) ?? URL(string: defaultBaseURL)!
    }

    struct GenerateResponse: Codable {
        struct GeneratedListing: Codable {
            var platform: String
            var fields: [ListingField]
        }
        var title: String
        var summary: String
        var listings: [GeneratedListing]
        /// Optional: an older backend deployment won't send it.
        var marketFit: MarketFit?
        var ebayDraft: EbayDraft
    }

    /// A failure worth showing to a person: what went wrong, what to do about it,
    /// and the raw payload kept aside for a support email.
    struct APIError: LocalizedError, Identifiable {
        var id = UUID()
        var message: String
        var fix: String?
        var detail: String?
        /// eBay's own numeric error id, when the failure came from eBay.
        var code: Int?
        /// The HTTP status, kept separate from `code` so an eBay error id and a
        /// transport failure can't be mistaken for each other.
        var httpStatus: Int?

        var errorDescription: String? { message }

        init(message: String, fix: String? = nil, detail: String? = nil, code: Int? = nil, httpStatus: Int? = nil) {
            self.message = message
            self.fix = fix
            self.detail = detail
            self.code = code
            self.httpStatus = httpStatus
        }

        /// Body for a support email — the technical detail a person shouldn't have to read.
        var supportBody: String {
            var lines = ["", "---", "Please keep the details below, they help us diagnose it.", ""]
            lines.append("What failed: \(message)")
            if let code { lines.append("eBay error code: \(code)") }
            if let detail { lines.append("Details: \(detail)") }
            lines.append("App version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
            lines.append("iOS: \(UIDevice.current.systemVersion)")
            return lines.joined(separator: "\n")
        }
    }

    /// Encodes photos as base64 JPEGs small enough for the server to accept, stepping
    /// down resolution and quality until they fit. Vercel rejects bodies over 4.5 MB,
    /// so the budget leaves headroom for the surrounding JSON.
    /// Off the main thread, always.
    ///
    /// `encodedImages` resizes, JPEG-encodes and base64s every photo, and
    /// repeats the whole pass up to four times to fit the upload budget. Run on
    /// the main actor that blocks rendering for seconds: the Generate button
    /// never repaints as disabled, so it looks like the tap didn't register and
    /// the seller taps again — which is how one intent became two items.
    private static func encodedImagesOffMain(
        from photos: [UIImage],
        maxDimension: CGFloat,
        quality: CGFloat
    ) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            encodedImages(from: photos, maxDimension: maxDimension, quality: quality)
        }.value
    }

    private static func encodedImages(from photos: [UIImage], maxDimension: CGFloat, quality: CGFloat) -> [String] {
        let budget = 3_000_000
        var dimension = maxDimension
        var quality = quality

        for _ in 0..<4 {
            let encoded = photos.compactMap { encode($0, dimension: dimension, quality: quality) }
            if encoded.reduce(0, { $0 + $1.count }) <= budget { return encoded }
            dimension *= 0.75
            quality = max(0.4, quality - 0.1)
        }

        return photos.prefix(4).compactMap { encode($0, dimension: dimension, quality: quality) }
    }

    /// One photo at a time inside its own pool. The resized bitmap is
    /// autoreleased, and a detached task has no run loop to drain it, so without
    /// this every photo's full-size buffer stays alive until the whole pass ends.
    private static func encode(_ photo: UIImage, dimension: CGFloat, quality: CGFloat) -> String? {
        autoreleasepool {
            photo.resized(maxDimension: dimension).jpegData(compressionQuality: quality)?.base64EncodedString()
        }
    }

    /// Identifies this installation to the backend's daily allowance — not the
    /// person using it.
    ///
    /// Kept in the Keychain rather than UserDefaults so deleting and
    /// reinstalling the app doesn't hand out a fresh allowance. It's a random
    /// UUID with nothing derived from the device, and the server only ever
    /// counts against it.
    static var installId: String {
        if let existing = Keychain.get("installId") { return existing }
        let fresh = UUID().uuidString
        Keychain.set(fresh, for: "installId")
        return fresh
    }

    /// A generation running on the server.
    struct JobStatus: Codable {
        var status: String
        var result: GenerateResponse?
        var error: String?
        var fix: String?

        var isPending: Bool { status == "pending" }
    }

    /// Starts a generation and returns immediately with a job id to poll.
    ///
    /// The synchronous call below makes the phone hold a connection open for as
    /// long as the provider takes, and connections past about a minute were
    /// being cut — "The network connection was lost", with the photos gone too.
    /// This starts the work and lets the phone check back.
    static func startGeneration(photos: [UIImage], notes: String, sessionToken: String?) async throws -> String {
        let images = await encodedImagesOffMain(from: photos, maxDimension: 1100, quality: 0.6)
        guard !images.isEmpty else { throw APIError(message: "No usable photos.") }

        var request = URLRequest(url: baseURL.appending(path: "/api/generate/start"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(installId, forHTTPHeaderField: "x-install-id")
        // Required: the backend only generates for a verified, allow-listed
        // account, because generation is what can reach a paid model.
        if let sessionToken { request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 60
        request.httpBody = try JSONEncoder().encode(["images": images, "notes": [notes]])

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response, accepting: [200, 202])

        struct Started: Codable { var jobId: String }
        return try JSONDecoder().decode(Started.self, from: data).jobId
    }

    /// Asks how a generation is getting on.
    static func generationStatus(jobId: String) async throws -> JobStatus {
        var request = URLRequest(url: baseURL.appending(path: "/api/generate/status/\(jobId)"))
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        return try JSONDecoder().decode(JobStatus.self, from: data)
    }

    /// Sends the item photos (+ optional notes) and gets back per-platform listing fields.
    static func generateListings(photos: [UIImage], notes: String, sessionToken: String?) async throws -> GenerateResponse {
        let images = await encodedImagesOffMain(from: photos, maxDimension: 1100, quality: 0.6)
        guard !images.isEmpty else { throw APIError(message: "No usable photos.") }

        var request = URLRequest(url: baseURL.appending(path: "/api/generate"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(installId, forHTTPHeaderField: "x-install-id")
        if let sessionToken { request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 120
        request.httpBody = try JSONEncoder().encode(["images": images, "notes": [notes]])

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        return try JSONDecoder().decode(GenerateResponse.self, from: data)
    }

    // MARK: - Sign-in

    struct SessionResponse: Codable {
        var sessionToken: String
        var email: String
        var listingsUsed: Int
        /// Nil means this account has no monthly cap.
        var listingsLimit: Int?
    }

    struct SessionCheck: Codable {
        var email: String
        var listingsUsed: Int
        var listingsLimit: Int?
    }

    /// Trades an Apple identity token for one of the backend's sessions.
    static func exchangeIdentityToken(provider: String, idToken: String) async throws -> SessionResponse {
        var request = URLRequest(url: baseURL.appending(path: "/api/auth/session"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        request.httpBody = try JSONEncoder().encode(["provider": provider, "idToken": idToken])

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        return try JSONDecoder().decode(SessionResponse.self, from: data)
    }

    /// Re-checks a stored session, so allow-list changes take effect without
    /// signing out and in again.
    static func checkSession(sessionToken: String) async throws -> SessionCheck {
        var request = URLRequest(url: baseURL.appending(path: "/api/auth/session"))
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        return try JSONDecoder().decode(SessionCheck.self, from: data)
    }

    struct EbayPostResponse: Codable {
        var listingId: String?
        var offerId: String
        var viewURL: String?
    }

    /// Publishes (or stages) a listing on eBay through the backend.
    static func postToEbay(draft: EbayDraft, photos: [Data], accessToken: String, publish: Bool, sessionToken: String?) async throws -> EbayPostResponse {
        struct Body: Codable {
            var accessToken: String
            var publish: Bool
            var draft: EbayDraft
            var images: [String]
        }
        var request = URLRequest(url: baseURL.appending(path: "/api/ebay/post"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The backend enforces the allow-list on every eBay write, so this is
        // required, not decorative.
        if let sessionToken { request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 180
        let images = encodedImages(from: photos.compactMap { UIImage(data: $0) }, maxDimension: 1400, quality: 0.7)
        request.httpBody = try JSONEncoder().encode(Body(accessToken: accessToken, publish: publish, draft: draft, images: images))

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        return try JSONDecoder().decode(EbayPostResponse.self, from: data)
    }

    /// What an eBay posting job reports back while it runs and when it ends.
    struct EbayJobStatus: Codable {
        struct Result: Codable {
            var offerId: String
            var listingId: String?
            var viewURL: String?
            var published: Bool
        }
        var status: String
        var ebayResult: Result?
        var error: String?
        var fix: String?

        var isPending: Bool { status == "pending" }
    }

    /// Starts an eBay post and returns immediately with a job id to poll.
    ///
    /// The synchronous `postToEbay` holds a connection open for the whole eBay
    /// chain, so leaving the app kills it and the seller never learns whether
    /// their item went live. This hands the work to the server instead.
    static func startEbayPost(
        draft: EbayDraft,
        photos: [Data],
        accessToken: String,
        publish: Bool,
        sessionToken: String?
    ) async throws -> String {
        struct Body: Codable {
            var accessToken: String
            var publish: Bool
            var draft: EbayDraft
            var images: [String]
        }
        var request = URLRequest(url: baseURL.appending(path: "/api/ebay/post/start"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let sessionToken { request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 60
        let images = await encodedImagesOffMain(
            from: photos.compactMap { UIImage(data: $0) }, maxDimension: 1400, quality: 0.7
        )
        request.httpBody = try JSONEncoder().encode(
            Body(accessToken: accessToken, publish: publish, draft: draft, images: images)
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response, accepting: [200, 202])

        struct Started: Codable { var jobId: String }
        return try JSONDecoder().decode(Started.self, from: data).jobId
    }

    /// Asks how an eBay post is getting on.
    static func ebayPostStatus(jobId: String) async throws -> EbayJobStatus {
        var request = URLRequest(url: baseURL.appending(path: "/api/ebay/status/\(jobId)"))
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        return try JSONDecoder().decode(EbayJobStatus.self, from: data)
    }

    /// Publishes a previously saved eBay draft offer.
    static func publishEbayOffer(offerId: String, accessToken: String, sessionToken: String?) async throws -> EbayPostResponse {
        var request = URLRequest(url: baseURL.appending(path: "/api/ebay/publish"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let sessionToken { request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 120
        request.httpBody = try JSONEncoder().encode(["accessToken": accessToken, "offerId": offerId])
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        struct Resp: Codable { var listingId: String?; var viewURL: String? }
        let resp = try JSONDecoder().decode(Resp.self, from: data)
        return EbayPostResponse(listingId: resp.listingId, offerId: offerId, viewURL: resp.viewURL)
    }

    static func refreshEbayToken(refreshToken: String) async throws -> (accessToken: String, expiresIn: Int) {
        var request = URLRequest(url: baseURL.appending(path: "/api/ebay/refresh"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["refreshToken": refreshToken])
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkOK(data: data, response: response)
        struct Resp: Codable { var accessToken: String; var expiresIn: Int }
        let resp = try JSONDecoder().decode(Resp.self, from: data)
        return (resp.accessToken, resp.expiresIn)
    }

    private static func checkOK(data: Data, response: URLResponse, accepting: Set<Int> = [200]) throws {
        guard let http = response as? HTTPURLResponse, accepting.contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            struct ErrBody: Codable {
                var error: String?
                var fix: String?
                var detail: String?
                var code: Int?
            }
            if let body = try? JSONDecoder().decode(ErrBody.self, from: data), let message = body.error {
                throw APIError(message: message, fix: body.fix, detail: body.detail, code: body.code, httpStatus: status)
            }
            if status == 413 {
                throw APIError(
                    message: "Those photos are too large to upload.",
                    fix: "Try again with fewer photos."
                )
            }
            throw APIError(
                message: "Couldn't reach the server.",
                fix: "Check your connection and try again.",
                detail: "HTTP \(status)"
            )
        }
    }
}

extension UIImage {
    func resized(maxDimension: CGFloat) -> UIImage {
        let largest = max(size.width, size.height)
        guard largest > maxDimension else { return self }
        let scale = maxDimension / largest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        // Scale 1, or `maxDimension` means points: the default format renders at
        // the screen scale, so "1400" came out 4200px on a 3x iPhone — 9x the
        // pixels, enough memory across a few photos for iOS to kill the app
        // mid-post (Dec 2026).
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in draw(in: CGRect(origin: .zero, size: newSize)) }
    }
}
