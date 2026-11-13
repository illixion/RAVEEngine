/*
 RAVE Engine — the words the sleeve packages put on screen themselves.

 Labels in a layout are plain strings: an app passes its own, already
 localised (a user-made deck is the user's words). These are the few the
 packages supply, in the presets and in RAVEPanel's default drawing, looked up
 in RAVESleeve's own String Catalog (`Resources/Localizable.xcstrings`), so
 they follow the app's language like the app's own strings do. A language
 shows only if the app's main bundle declares it too.

 Resolved when asked for: a preset built after a language change takes the
 new words; a layout saved as JSON keeps the words it was saved with.
 */

import Foundation

public enum RAVESleeveStrings {
    /// The media remote's page title.
    public static var nowPlaying: String {
        String(localized: "Now Playing", bundle: .module, comment: "Sleeve media remote: page title")
    }
    public static var volume: String {
        String(localized: "Volume", bundle: .module, comment: "Sleeve media remote: volume slider")
    }
    public static var play: String {
        String(localized: "Play", bundle: .module, comment: "Sleeve media remote: the play/pause toggle")
    }
    public static var next: String {
        String(localized: "Next", bundle: .module, comment: "Sleeve media remote: skip to the next item")
    }
    /// "Back 10 s".
    public static func back(seconds: Int) -> String {
        String(localized: "Back \(seconds) s", bundle: .module,
               comment: "Sleeve media remote: skip back; the number is seconds")
    }
    /// "Forward 10 s".
    public static func forward(seconds: Int) -> String {
        String(localized: "Forward \(seconds) s", bundle: .module,
               comment: "Sleeve media remote: skip forward; the number is seconds")
    }
    /// The centre of an open radial menu, which closes it.
    public static var close: String {
        String(localized: "Close", bundle: .module, comment: "Sleeve radial menu: the centre, which closes it")
    }
}
