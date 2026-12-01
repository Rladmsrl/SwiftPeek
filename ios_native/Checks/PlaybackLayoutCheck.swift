import Foundation
import CoreGraphics

@main
enum PlaybackLayoutCheck {
    static func main() {
        var checks = 0
        func verify(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            checks += 1
        }
        func check(_ size: CGSize, fullscreen: Bool, safeArea: CGRect? = nil, divisions: [CGRect] = [], occlusions: [CGRect] = []) {
            let result = PlaybackLayout(size: size, fullscreen: fullscreen, safeArea: safeArea,
                                        divisions: divisions, occlusions: occlusions)
            let bounds = CGRect(origin: .zero, size: size)
            for pane in [result.video, result.companion, result.safeControls] {
                verify(pane.width >= 0 && pane.height >= 0, "Negative pane")
                verify(pane.minX >= 0 && pane.minY >= 0 && pane.maxX <= bounds.maxX + 0.001 && pane.maxY <= bounds.maxY + 0.001, "Pane outside container")
            }
            verify(result.safeControls.minX >= result.video.minX - 0.001 && result.safeControls.minY >= result.video.minY - 0.001
                   && result.safeControls.maxX <= result.video.maxX + 0.001 && result.safeControls.maxY <= result.video.maxY + 0.001,
                   "Controls outside video")
            for division in divisions {
                for pane in [result.video, result.companion] {
                    let overlap = pane.intersection(division)
                    verify(overlap.isNull || overlap.isEmpty, "Content crosses division")
                }
            }
            for occlusion in occlusions {
                let companionOverlap = result.companion.intersection(occlusion)
                verify(companionOverlap.isNull || companionOverlap.isEmpty, "Companion crosses occlusion")
                if !fullscreen {
                    let videoOverlap = result.video.intersection(occlusion)
                    verify(videoOverlap.isNull || videoOverlap.isEmpty, "Non-fullscreen video crosses occlusion")
                }
            }
            let overlap = result.video.intersection(result.companion)
            verify(overlap.isNull || overlap.isEmpty, "Video and companion overlap")
            if !fullscreen && size.width > 0 && size.height > 0 && divisions.isEmpty && occlusions.isEmpty {
                verify(result.video.height > 0 && result.companion.height > 0, "Missing pane while browsing")
            }
        }

        // Sweep container sizes, not a list of known device dimensions. These
        // include very narrow Split View, short landscape, and large text layouts.
        for width in stride(from: 240, through: 1400, by: 20) {
            for height in stride(from: 180, through: 1200, by: 30) {
                let size = CGSize(width: width, height: height)
                for fullscreen in [false, true] {
                    check(size, fullscreen: fullscreen)
                    let book = CGRect(x: size.width * 0.47, y: 0, width: 24, height: size.height)
                    let tabletop = CGRect(x: 0, y: size.height * 0.48, width: size.width, height: 24)
                    check(size, fullscreen: fullscreen, divisions: [book])
                    check(size, fullscreen: fullscreen, divisions: [tabletop])
                    check(size, fullscreen: fullscreen, divisions: [book], occlusions: [CGRect(x: 8, y: 6, width: 24, height: 24)])
                    check(size, fullscreen: fullscreen, occlusions: [CGRect(x: size.width - 36, y: 0, width: 36, height: 36)])
                    let edgeFold = CGRect(x: -10, y: 0, width: 20, height: size.height)
                    check(size, fullscreen: fullscreen, divisions: [edgeFold])
                    let edgeLayout = PlaybackLayout(size: size, fullscreen: fullscreen, divisions: [edgeFold])
                    verify(edgeLayout.video.width > 0 && edgeLayout.video.height > 0, "Edge fold must not remove video")
                }
            }
        }
        check(.zero, fullscreen: false)
        check(.zero, fullscreen: true)
        let portrait = PlaybackLayout(size: CGSize(width: 390, height: 700), fullscreen: false)
        verify(portrait.companion.minY == portrait.video.maxY, "Portrait must stack")
        let landscape = PlaybackLayout(size: CGSize(width: 800, height: 320), fullscreen: false)
        verify(landscape.companion.minX > landscape.video.maxX, "Landscape must preserve side panel")
        let shortWide = PlaybackLayout(size: CGSize(width: 594, height: 350), fullscreen: false)
        verify(shortWide.companion.minX > shortWide.video.maxX && shortWide.companion.height == 350,
               "A wide outer-display container must leave a useful companion panel")
        let full = PlaybackLayout(size: CGSize(width: 390, height: 700), fullscreen: true)
        verify(full.companion.isEmpty && full.video.height == 700, "Fullscreen must respect explicit intent")

        // Duo inner screen landscape fullscreen: must fill full 951x669 with no right black bar,
        // while controls keep clear of the 34pt bottom home indicator without shrinking right width.
        let duoInner = PlaybackLayout(
            size: CGSize(width: 951, height: 669),
            fullscreen: true,
            safeArea: CGRect(x: 0, y: 0, width: 951, height: 635),
            occlusions: [CGRect(x: 884.67, y: 399.67, width: 37, height: 37), CGRect(x: 869, y: 382, width: 82, height: 84)]
        )
        verify(duoInner.video == CGRect(x: 0, y: 0, width: 951, height: 669), "Duo inner fullscreen video must use full width and height")
        verify(duoInner.companion.isEmpty, "Duo inner fullscreen must hide companion")
        verify(duoInner.safeControls == CGRect(x: 0, y: 0, width: 951, height: 635), "Duo inner fullscreen controls must respect bottom safe area without trailing gap")

        // Duo inner portrait fullscreen with top-edge camera: video stays full-bleed, top controls shift below camera.
        let duoInnerPortrait = PlaybackLayout(
            size: CGSize(width: 669, height: 951),
            fullscreen: true,
            safeArea: CGRect(x: 0, y: 0, width: 669, height: 917),
            occlusions: [CGRect(x: 382, y: 0, width: 84, height: 82)]
        )
        verify(duoInnerPortrait.video == CGRect(x: 0, y: 0, width: 669, height: 951), "Duo inner portrait fullscreen video must remain full-bleed")
        verify(duoInnerPortrait.safeControls == CGRect(x: 0, y: 82, width: 669, height: 835), "Top-edge camera must offset fullscreen top controls")

        // Duo outer screen landscape fullscreen: full-bleed video, controls clear left 84pt & bottom 34pt.
        let duoOuter = PlaybackLayout(
            size: CGSize(width: 678, height: 466),
            fullscreen: true,
            safeArea: CGRect(x: 84, y: 0, width: 594, height: 432)
        )
        verify(duoOuter.video == CGRect(x: 0, y: 0, width: 678, height: 466), "Duo outer fullscreen video must extend edge-to-edge")
        verify(duoOuter.safeControls == CGRect(x: 84, y: 0, width: 594, height: 432), "Duo outer fullscreen controls must stay inside hardware safe area")

        // Half-folded fullscreen still respects the fold and keeps companion inside safe area.
        let duoBookFullscreen = PlaybackLayout(
            size: CGSize(width: 951, height: 669),
            fullscreen: true,
            safeArea: CGRect(x: 0, y: 0, width: 951, height: 635),
            divisions: [CGRect(x: 463, y: 0, width: 25, height: 669)]
        )
        verify(duoBookFullscreen.video == CGRect(x: 0, y: 0, width: 463, height: 669), "Half-folded fullscreen video must stop at fold")
        verify(duoBookFullscreen.companion == CGRect(x: 488, y: 0, width: 463, height: 635), "Half-folded fullscreen companion must respect fold and safe area")

        print("Playback layout: \(checks) assertions passed")
    }
}
