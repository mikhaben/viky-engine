import Carbon.HIToolbox
import Foundation
import Testing

@testable import VikyEngineAppleDesktop

@MainActor
@Suite("Paste key resolution")
struct PasteKeyResolverTests {
    private func layoutData(for inputSourceID: String) -> Data? {
        let filter = [kTISPropertyInputSourceID as String: inputSourceID] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
            let source = list.first,
            let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        return Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
    }

    private var keyboardType: UInt32 { UInt32(LMGetKbdType()) }

    @Test("keyCode(producing:) finds v on the US layout")
    func usLayoutResolvesV() throws {
        let data = try #require(layoutData(for: "com.apple.keylayout.US"))
        let code = PasteKeyResolver.keyCode(
            producing: "v", layoutData: data,
            modifierState: PasteKeyResolver.commandModifierState, keyboardType: keyboardType)
        #expect(code == 9)
    }

    @Test("keyCode(producing:) finds v where Dvorak puts it, not where QWERTY does")
    func dvorakLayoutResolvesV() throws {
        let data = try #require(layoutData(for: "com.apple.keylayout.Dvorak"))
        let code = PasteKeyResolver.keyCode(
            producing: "v", layoutData: data,
            modifierState: PasteKeyResolver.commandModifierState, keyboardType: keyboardType)
        #expect(code == CGKeyCode(kVK_ANSI_Period))
    }

    @Test("keyCode(producing:) returns nil for a character the layout cannot produce")
    func unproducibleCharacterIsNil() throws {
        let data = try #require(layoutData(for: "com.apple.keylayout.US"))
        let code = PasteKeyResolver.keyCode(
            producing: "€", layoutData: data,
            modifierState: PasteKeyResolver.commandModifierState, keyboardType: keyboardType)
        #expect(code == nil)
    }

    @Test("the candidate chain falls through a non-Latin layout to an ASCII-capable one")
    func russianFallsThroughToASCIICapable() throws {
        let russian = try #require(layoutData(for: "com.apple.keylayout.Russian"))
        let us = try #require(layoutData(for: "com.apple.keylayout.US"))
        #expect(PasteKeyResolver.candidateLayoutData().isEmpty == false)

        let resolved = [russian, us].lazy.compactMap {
            PasteKeyResolver.keyCode(
                producing: "v", layoutData: $0,
                modifierState: PasteKeyResolver.commandModifierState, keyboardType: keyboardType)
        }.first
        #expect(resolved == 9)
    }
}

@Suite("Synthetic paste modifier gate")
struct PasterModifierGateTests {
    @MainActor
    @Test("control, option, and shift each hold the paste back")
    func interferingModifiersWait() {
        #expect(Paster.shouldWaitForModifiers(flags: .maskControl))
        #expect(Paster.shouldWaitForModifiers(flags: .maskAlternate))
        #expect(Paster.shouldWaitForModifiers(flags: .maskShift))
        #expect(Paster.shouldWaitForModifiers(flags: [.maskControl, .maskAlternate, .maskShift]))
        #expect(Paster.shouldWaitForModifiers(flags: [.maskCommand, .maskShift]))
    }

    @MainActor
    @Test("no interfering modifier means paste immediately")
    func harmlessFlagsDontWait() {
        #expect(Paster.shouldWaitForModifiers(flags: []) == false)
        #expect(Paster.shouldWaitForModifiers(flags: .maskCommand) == false)
        #expect(Paster.shouldWaitForModifiers(flags: .maskAlphaShift) == false)
        #expect(Paster.shouldWaitForModifiers(flags: [.maskSecondaryFn, .maskNumericPad]) == false)
    }
}
