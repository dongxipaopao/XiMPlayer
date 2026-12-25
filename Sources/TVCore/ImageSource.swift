import Foundation

/// R46: a picture source (500px and kin) lists each photo as an episode whose
/// play address is the image file itself. Such an address is direct media —
/// it must never go to web detection/sniffing ("enter a valid HTTP address")
/// nor to AVPlayer ("can't play"); the app shows it in the full-screen image
/// viewer instead, Left/Right (or a swipe) stepping through the episodes.
public enum ImageSource {
    public static let extensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "avif", "heic", "heif", "tif", "tiff",
    ]

    /// Whether `url` names an image file. The query is ignored (signed CDN
    /// links carry `?s=2&sig=…`), and a spider proxy's `ext=.jpg` counts too.
    public static func isImage(_ url: URL) -> Bool {
        if extensions.contains(url.pathExtension.lowercased()) { return true }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        for item in items where item.name == "ext" {
            let ext = (item.value ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if extensions.contains(ext) { return true }
        }
        return false
    }

    public static func isImage(address: String) -> Bool {
        guard let url = try? WebAddress.resolve(address) else { return false }
        return isImage(url)
    }
}
