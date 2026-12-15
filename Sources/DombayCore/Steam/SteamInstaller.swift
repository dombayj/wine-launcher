import Foundation

/// What a download returned. `finalURL` is where the data really came from,
/// after any redirects.
public struct SteamDownload: Sendable {
    public let statusCode: Int
    public let finalURL: URL
    public let data: Data

    public init(statusCode: Int, finalURL: URL, data: Data) {
        self.statusCode = statusCode
        self.finalURL = finalURL
        self.data = data
    }
}

/// Fetches a URL. Injectable so that tests never use the network.
public typealias SteamDownloader = @Sendable (URL) async throws -> SteamDownload

enum SteamInstaller {
    static let url = URL(string: "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe")!
    static let minimumSize = 1024 * 1024
    static let maximumSize = 50 * 1024 * 1024

    /// Returns the installer's bytes, or says why it cannot be used.
    static func validate(_ download: SteamDownload) throws -> Data {
        guard download.statusCode == 200 else { throw SteamError.badDownloadStatus(download.statusCode) }
        guard download.finalURL.scheme?.lowercased() == "https" else {
            throw SteamError.insecureDownload(download.finalURL.absoluteString)
        }
        let size = download.data.count
        guard size >= minimumSize, size <= maximumSize else { throw SteamError.badDownloadSize(size) }
        guard download.data.starts(with: [0x4D, 0x5A]) else { throw SteamError.notAWindowsProgram }   // "MZ"
        return download.data
    }

    /// The real downloader. It stops reading just past the size limit.
    static let urlSessionDownloader: SteamDownloader = { url in
        do {
            let (bytes, response) = try await URLSession.shared.bytes(from: url)
            guard let http = response as? HTTPURLResponse else {
                throw SteamError.downloadFailed("the server did not answer with HTTP.")
            }
            var data = Data()
            if http.statusCode == 200 {
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > maximumSize { break }
                }
            }
            return SteamDownload(statusCode: http.statusCode, finalURL: http.url ?? url, data: data)
        } catch let error as SteamError {
            throw error
        } catch {
            throw SteamError.downloadFailed((error as NSError).localizedDescription)
        }
    }
}
