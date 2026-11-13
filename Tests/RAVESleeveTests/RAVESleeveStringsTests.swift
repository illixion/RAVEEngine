import Foundation
import Testing
@testable import RAVESleeve

/// The sleeve's own words come from its String Catalog, not from literals in
/// code: the catalog is compiled into the target's bundle, every string the
/// presets use is a key in it, and the English base reads as before.
@Suite struct RAVESleeveStringsTests {
    @Test func theCatalogShipsInTheTargetsBundle() {
        let bundle = Bundle.module
        #expect(bundle.localizations.contains("en"))
        for key in ["Now Playing", "Volume", "Play", "Next", "Back %lld s", "Forward %lld s", "Close"] {
            let found = bundle.localizedString(forKey: key, value: "\u{0}missing", table: nil)
            #expect(found != "\u{0}missing", "\(key) is not in the catalog")
        }
    }

    @Test func theMediaRemoteReadsInEnglish() {
        let page = RAVESleevePresets.mediaRemote(skipSeconds: 15, volume: true)
        #expect(page.title == "Now Playing")
        let labels = page.rows.joined().compactMap(\.label)
        #expect(labels == ["Back 15 s", "Play", "Forward 15 s", "Next", "Volume"])
        #expect(RAVESleeveStrings.close == "Close")
    }
}
