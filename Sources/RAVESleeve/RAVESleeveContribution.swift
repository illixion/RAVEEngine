//
//  RAVESleeveContribution.swift
//  RAVESleeve
//
//  Pages one module puts on another module's sleeve. Under Nexus several apps run as
//  modules of one immersive space, but only the module that owns the space shows a
//  sleeve (Longwave's PCVR sleeve while a game streams). A module that has controls
//  worth reaching there, such as the character's listen, mute and hologram toggles,
//  publishes a contribution on the module bus; the sleeve's owner appends its pages
//  and routes presses back over the bus.
//
//  The bus carries it as a feed: `RAVEFeedKey<RAVESleeveContribution>(RAVESleeveContribution.feedName)`.
//  RAVESleeve doesn't import RAVEModuleBus, so each side builds that key itself.
//
//  The contract:
//  - The feed keeps only the latest value, so the host keeps one contribution per
//    `module` from every publish it hears, and drops a module's entry when a
//    contribution arrives with no pages (publish that on teardown) or the module retires.
//  - A contributor republishes whenever a tile's state changes; states are keyed by tile id.
//  - Tile ids must be unique across the host's layout: prefix them with the module.
//  - A press goes back as `RAVEModuleBus.invoke(action.id, arguments)`, so every
//    action id on a contributed page is a bus action the contributor registered.
//    Arguments: a button or a finished hold sends none; a toggle sends `on` (bool, the
//    state it should become); a slider sends `value` (number, 0...1); an action's own
//    `argument`, when set, goes as `argument` (string). `page`, `radial` and `dock`
//    controls stay on the host's sleeve and are not routed.
//

import Foundation

public struct RAVESleeveContribution: Sendable, Equatable {
    /// The feed name both sides build their `RAVEFeedKey` from.
    public static let feedName = "sleeve.contribution"

    /// The contributing module's bus id.
    public var module: String
    /// Pages to append to the host's outer face, in order. Empty withdraws the contribution.
    public var pages: [RAVESleevePage]
    /// Current state of the contributed tiles, by tile id.
    public var states: [String: RAVESleeveTileState]

    public init(module: String, pages: [RAVESleevePage], states: [String: RAVESleeveTileState] = [:]) {
        self.module = module
        self.pages = pages
        self.states = states
    }

    /// What `module` publishes to take its pages back off the host's sleeve.
    public static func withdrawn(_ module: String) -> RAVESleeveContribution {
        RAVESleeveContribution(module: module, pages: [])
    }

    /// The bus action ids a press on these pages can invoke, for a host that checks
    /// them before routing.
    public var actionIDs: Set<String> {
        var ids = Set<String>()
        for page in pages {
            for row in page.rows {
                for tile in row {
                    switch tile.control {
                    case .button(let action), .toggle(let action), .slider(let action):
                        ids.insert(action.id)
                    case .hold(let action, _):
                        ids.insert(action.id)
                    default:
                        break
                    }
                }
            }
        }
        return ids
    }
}
