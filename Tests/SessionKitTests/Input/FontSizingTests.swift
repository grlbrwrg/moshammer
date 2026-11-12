import MoshammerConfig
import SessionKit
import Testing

@Suite struct FontSizingTests {
    @Test func quantizesToHalfPointsWithinTheThemeRange() {
        #expect(FontSizing.quantize(13) == 13)
        #expect(FontSizing.quantize(13.2) == 13)
        #expect(FontSizing.quantize(13.25) == 13.5)
        #expect(FontSizing.quantize(13.74) == 13.5)
        #expect(FontSizing.quantize(13.75) == 14)
        #expect(FontSizing.quantize(2) == 6)
        #expect(FontSizing.quantize(100) == 48)
        #expect(FontSizing.quantize(.nan) == 6)
        #expect(FontSizing.quantize(30, in: FontSizing.pinchRange) == 28)
    }

    @Test func sessionStartsWithTheThemeSize() {
        var theme = Presets.dracula
        #expect(FontSizing.sessionSize(for: theme) == 13)
        theme.fontSize = 14.5
        #expect(FontSizing.sessionSize(for: theme) == 14.5)
        theme.fontSize = 11.3
        #expect(FontSizing.sessionSize(for: theme) == 11.5)
        theme.fontSize = 36
        #expect(FontSizing.sessionSize(for: theme) == 36)
    }

    @Test func pinchScalesFromTheStartSizeInHalfPointSteps() {
        #expect(FontSizing.pinched(from: 13, scale: 1) == 13)
        #expect(FontSizing.pinched(from: 13, scale: 1.01) == 13)
        #expect(FontSizing.pinched(from: 13, scale: 1.04) == 13.5)
        #expect(FontSizing.pinched(from: 13, scale: 1.5) == 19.5)
        #expect(FontSizing.pinched(from: 13, scale: 0.5) == 8)
        #expect(FontSizing.pinched(from: 13, scale: 0.75) == 10)
        #expect(FontSizing.pinched(from: 13, scale: 5) == 28)
        #expect(FontSizing.pinched(from: 13, scale: 0) == 13)
        #expect(FontSizing.pinched(from: 13, scale: .infinity) == 13)
    }

    @Test func aSizeOutsideThePinchRangeOnlyMovesTowardsIt() {
        // A hand-edited theme with 36 pt: pinching out does not grow it, pinching in shrinks it.
        #expect(FontSizing.pinched(from: 36, scale: 1.5) == 36)
        #expect(FontSizing.pinched(from: 36, scale: 0.5) == 18)
        #expect(FontSizing.pinched(from: 6, scale: 0.5) == 6)
        #expect(FontSizing.pinched(from: 6, scale: 2) == 12)
    }

    @Test func menuSteps() {
        #expect(FontSizing.stepped(13, by: 1) == 14)
        #expect(FontSizing.stepped(13.5, by: -1) == 12.5)
        #expect(FontSizing.stepped(28, by: 1) == 28)
        #expect(FontSizing.stepped(8, by: -1) == 8)
        #expect(FontSizing.stepped(36, by: 1) == 36)
        #expect(FontSizing.stepped(36, by: -1) == 35)
    }

    @Test func labels() {
        #expect(FontSizing.label(13) == "13 pt")
        #expect(FontSizing.label(13.5) == "13.5 pt")
    }
}
