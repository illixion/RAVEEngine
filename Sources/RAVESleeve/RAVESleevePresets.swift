/*
 RAVE Engine — sleeve pages more than one app wears.

 A page here is a starting point an app adds to its own layout: the ids and
 actions are fixed so the glue is the same everywhere, the look is each app's.
 Its labels are localised (`RAVESleeveStrings`), in the language current when
 the page is built.
 */

import Foundation

public enum RAVESleevePresets {
    /// Tile ids of `mediaRemote`, for the app's tile state.
    public enum MediaTile {
        public static let title = "media.title"
        public static let progress = "media.progress"
        public static let back = "media.back"
        public static let playPause = "media.playPause"
        public static let forward = "media.forward"
        public static let next = "media.next"
        public static let volume = "media.volume"
    }

    /// Action ids of `mediaRemote`. Play, pause, skip and next are RAVEModuleBus's
    /// `RAVEMediaActionID` values, so a player that registered
    /// `RAVEMediaActions` on a bus is driven by sending the event's action
    /// straight to it. `seek` and `volume` carry the slider's fraction in the
    /// event; neither is a bus action.
    public enum MediaAction {
        public static let play = "media.play"
        public static let pause = "media.pause"
        public static let skip = "media.skip"
        public static let next = "media.next"
        public static let seek = "media.seek"
        public static let volume = "media.volume"
    }

    /// A remote for whatever is playing: the title, a seek bar, and back,
    /// play/pause, forward and next. Hypnos's HUD and Big Screen modes are
    /// the first wearers.
    ///
    /// The app keeps `MediaTile.title`'s text, `progress`'s fraction and
    /// `playPause`'s `isOn` (playing) current. A `.toggled(true)` on
    /// `playPause` means play, `.toggled(false)` pause; its action id is
    /// `MediaAction.play` either way.
    ///
    /// With `volume`, a fourth row is a volume slider (`MediaTile.volume`,
    /// whose fraction the app keeps current too): for a player whose own
    /// controls have one, as Hypnos's do.
    public static func mediaRemote(id: String = "media", skipSeconds: Int = 10,
                                   volume: Bool = false, seekHoldSeconds: TimeInterval? = nil) -> RAVESleevePage {
        var page = transport(id: id, skipSeconds: skipSeconds, seekHoldSeconds: seekHoldSeconds)
        if volume {
            page.rows.append([RAVESleeveTile(MediaTile.volume, .slider(RAVESleeveAction(MediaAction.volume)),
                                             label: RAVESleeveStrings.volume, span: 4)])
        }
        return page
    }

    private static func transport(id: String, skipSeconds: Int, seekHoldSeconds: TimeInterval?) -> RAVESleevePage {
        RAVESleevePage(id, title: RAVESleeveStrings.nowPlaying, rows: [
            [RAVESleeveTile(MediaTile.title, .label, span: 4)],
            [RAVESleeveTile(MediaTile.progress, .slider(RAVESleeveAction(MediaAction.seek)),
                            span: 4, sliderHoldSeconds: seekHoldSeconds)],
            [
                RAVESleeveTile(MediaTile.back, .button(RAVESleeveAction(MediaAction.skip, argument: "-\(skipSeconds)")),
                               label: RAVESleeveStrings.back(seconds: skipSeconds), icon: "gobackward.\(skipSeconds)"),
                RAVESleeveTile(MediaTile.playPause, .toggle(RAVESleeveAction(MediaAction.play)),
                               label: RAVESleeveStrings.play, icon: "playpause.fill", role: .primary),
                RAVESleeveTile(MediaTile.forward, .button(RAVESleeveAction(MediaAction.skip, argument: "\(skipSeconds)")),
                               label: RAVESleeveStrings.forward(seconds: skipSeconds), icon: "goforward.\(skipSeconds)"),
                RAVESleeveTile(MediaTile.next, .button(RAVESleeveAction(MediaAction.next)),
                               label: RAVESleeveStrings.next, icon: "forward.end.fill"),
            ],
        ])
    }
}
