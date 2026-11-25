import UIKit

/// The native half of the cameras in the panel: the stills the page asks for travel as data
/// URLs, and a snapshot the person takes goes to the share sheet (Save Image puts it in Photos).
enum CameraSupport {
    static func dataURL(_ jpeg: Data) -> String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }

    static func image(fromDataURL text: String) -> UIImage? {
        guard let comma = text.firstIndex(of: ","), let data = Data(base64Encoded: String(text[text.index(after: comma)...])) else { return nil }
        return UIImage(data: data)
    }

    /// Offers `image` to save or send, from the window `view` is in.
    @MainActor
    static func share(_ image: UIImage, from view: UIView) {
        guard var top = view.window?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY * 0.6, width: 1, height: 1)
        }
        top.present(sheet, animated: true)
    }
}
