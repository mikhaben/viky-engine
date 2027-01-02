import Carbon.HIToolbox
import CoreGraphics
import Foundation

public enum PasteKeyResolver {
    static let commandModifierState = UInt32((cmdKey >> 8) & 0xFF)

    public static let fallbackKeyCode: CGKeyCode = 9

    public enum Resolution: Equatable {
        case key(CGKeyCode)
        case noLayoutData
        case unresolvable
    }

    static func keyCode(
        producing character: Character, layoutData: Data, modifierState: UInt32,
        keyboardType: UInt32
    ) -> CGKeyCode? {
        layoutData.withUnsafeBytes { raw -> CGKeyCode? in
            guard let base = raw.baseAddress else { return nil }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            for code in 0..<128 as Range<UInt16> {
                var deadKeyState: UInt32 = 0
                var length = 0
                var buffer = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDown), modifierState, keyboardType,
                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, buffer.count,
                    &length, &buffer)
                guard status == noErr, length > 0 else { continue }
                let produced = String(utf16CodeUnits: buffer, count: length)
                if produced.count == 1, produced.first == character { return CGKeyCode(code) }
            }
            return nil
        }
    }

    static func candidateLayoutData() -> [Data] {
        var seen: [Data] = []
        for source in [
            TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
        ] {
            guard let source, let data = layoutData(of: source) else { continue }
            if !seen.contains(data) { seen.append(data) }
        }
        return seen
    }

    private static func layoutData(of source: TISInputSource) -> Data? {
        guard let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        return Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
    }

    @MainActor
    public static func pasteKeyCode() -> Resolution {
        let candidates = candidateLayoutData()
        guard !candidates.isEmpty else { return .noLayoutData }
        let keyboardType = UInt32(LMGetKbdType())
        for data in candidates {
            if let code = keyCode(
                producing: "v", layoutData: data, modifierState: commandModifierState,
                keyboardType: keyboardType)
            {
                return .key(code)
            }
        }
        return .unresolvable
    }
}
