import Testing
@testable import Notchinho

/// Which displays get the notch: only one that shows the notch on Macs that have one
/// (nothing while mirrored to a TV or with the lid closed); a virtual notch on Macs without.
@Suite("Display layout")
struct DisplayLayoutTests {
    private typealias Display = DisplayLayout.Display

    private let builtIn = Display(id: 1, hasNotch: true, isMirrored: false)
    private let external = Display(id: 2, hasNotch: false, isMirrored: false)

    private func layout(_ displays: [Display], all: Bool = false, macHasNotch: Bool = true) -> DisplayLayout {
        DisplayLayout(displays: displays, showOnAllDisplays: all, macHasNotch: macHasNotch)
    }

    @Test func onlyTheNotchDisplayByDefault() {
        // The external display has the menu bar (first), the notch still wins.
        let layout = layout([external, builtIn])
        #expect(layout.primary == 1)
        #expect(layout.shown == [1])
    }

    @Test func everyDisplayWhenAskedFor() {
        let layout = layout([builtIn, external], all: true)
        #expect(layout.primary == 1)
        #expect(layout.shown == [1, 2])
    }

    @Test func nothingWhileMirrored() {
        // Mirroring to a TV: one display for the mirror set, notch or not ("optimize for").
        for display in [Display(id: 1, hasNotch: true, isMirrored: true), Display(id: 1, hasNotch: false, isMirrored: true)] {
            let layout = layout([display], all: true)
            #expect(layout.primary == nil)
            #expect(layout.shown.isEmpty)
        }
    }

    @Test func mirroredDisplaysAreSkippedEvenWhenAskedForAll() {
        let tv = Display(id: 3, hasNotch: false, isMirrored: true)
        #expect(layout([builtIn, tv], all: true).shown == [1])
    }

    @Test func nothingWithTheLidClosed() {
        let layout = layout([external], all: true)
        #expect(layout.primary == nil)
        #expect(layout.shown.isEmpty)
    }

    @Test func virtualNotchOnMacsWithoutOne() {
        let other = Display(id: 3, hasNotch: false, isMirrored: false)
        let layout = layout([external, other], macHasNotch: false)
        #expect(layout.primary == 2, "the menu-bar display")
        #expect(layout.shown == [2])
        #expect(self.layout([Display(id: 2, hasNotch: false, isMirrored: true)], macHasNotch: false).shown.isEmpty,
                "not while mirrored either")
    }
}
