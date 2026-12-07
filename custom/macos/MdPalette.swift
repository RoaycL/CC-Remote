import Cocoa

enum MdAppearance {
    static var supportsDark: Bool {
        if #available(macOS 10.15, *) { return true }
        return false
    }

    static func apply(_ preference: String? = nil) {
        guard supportsDark else {
            NSApp.appearance = NSAppearance(named: .aqua)
            return
        }
        do {
            let bridge = MdBridge.shared
            let mode: String
            // Dark is opt-in for now (md-dark-mode=Y): UU ships no dark palette,
            // so ours is unverified against it. Anything else stays light.
            if let preference = preference {
                mode = preference
            } else {
                mode = try bridge.localOption("md-dark-mode") == "Y" ? bridge.localOption("theme") : "light"
            }
            switch mode {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            default: NSApp.appearance = nil
            }
        } catch {
            NSLog("MyDesk appearance: %@", String(describing: error))
            NSApp.appearance = NSAppearance(named: .aqua)
        }
    }
}

enum MdPalette {
    static let surface = color(0xFFFFFF, 0x242429)
    static let text = color(0x262626, 0xFFFFFF, darkAlpha: 0.88)
    static let secondary = color(0x606266, 0xFFFFFF, darkAlpha: 0.66)
    static let muted = color(0x8A8D91, 0xFFFFFF, darkAlpha: 0.44)
    static let accent = color(0x3A7BFC, 0x3A7BFC)
    static let accentText = color(0x3A7BFC, 0x8CB8FF)
    static let accentWash = color(0xDEEAFF, 0x454752)
    static let statusOn = color(0x262626, 0x5E6170)
    static let danger = color(0xE63E2A, 0xFA4B5A)
    static let hoverOverlay = color(0x000000, 0xFFFFFF, alpha: 0.06, darkAlpha: 0.08)
    static let wallpaperMask = color(0xFFFFFF, 0x000000, alpha: 0.22)
    static let wallpaperPreviewScale: CGFloat = 1.05
    static let wallpaperPreviewSigma: CGFloat = 2.5
    static let powerSurface = color(0xFFFFFF, 0x454752, alpha: 0.92, darkAlpha: 1)
    static let powerHover = color(0xFFFFFF, 0x515461)

    static func color(_ light: UInt32, _ dark: UInt32,
                      alpha: CGFloat = 1, darkAlpha: CGFloat? = nil) -> NSColor {
        guard #available(macOS 10.15, *) else { return rgb(light, alpha) }
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return rgb(isDark ? dark : light, isDark ? darkAlpha ?? alpha : alpha)
        }
    }

    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

extension NSColor {
    // The existing light values also cover the forced-light fallback.
    convenience init(md hex: UInt32) {
        guard #available(macOS 10.15, *) else {
            self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                      green: CGFloat((hex >> 8) & 0xFF) / 255,
                      blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            return
        }
        self.init(name: nil) { appearance in
            guard appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua else {
                return MdPalette.rgb(hex)
            }
            switch hex {
            case 0xFFFFFF, 0xF9F9F9: return MdPalette.rgb(0x242429)
            case 0xFBFBFB, 0xFAFAFA, 0xF7F8FA, 0xF4F4F4, 0xF4F5F7,
                 0xF0F1F3, 0xF2F5FA: return MdPalette.rgb(0x28282F)
            case 0xF8F8F8, 0xF5F5F5, 0xF2F3F5, 0xF5F8FF, 0xEDEDED,
                 0xEFEFEF, 0xEBEBEB, 0xEBEDF0, 0xEDEFF2, 0xF0F0F0, 0xF3F3F3:
                return MdPalette.rgb(0xFFFFFF, 0.08) // N600
            case 0xE4E6EA, 0xE5E5E5, 0xE5E6EB, 0xE6E6E6, 0xC3C8D0, 0xC9CDD4,
                 0xD5D8DD, 0xDFE1E5, 0xDFE2E8, 0xE1E4E8:
                return MdPalette.rgb(0xFFFFFF, 0.12) // N500
            case 0xE9ECF1, 0xE9EBEE, 0xEAEAEA, 0xB0B3B8, 0xD0D2D6:
                return MdPalette.rgb(0xFFFFFF, 0.22) // N400
            case 0x747474, 0x9A9DA3: return MdPalette.rgb(0xFFFFFF, 0.44) // N300
            case 0xD6EDFF: return MdPalette.rgb(0x7DAAF0)
            case 0xDEF0FF: return MdPalette.rgb(0x454752)
            case 0xB4232A, 0xE63E2A: return MdPalette.rgb(0xFA4B5A)
            case 0xFFF1F1, 0xF6C9CA: return MdPalette.rgb(0xFA4B5A, 0.22)
            case 0xFFF6E5, 0xFEF3C7: return MdPalette.rgb(0x28282F)
            case 0xF5DDB0: return MdPalette.rgb(0xFFFFFF, 0.12)
            case 0x6B4200, 0x8A6420, 0xB26B00, 0xD97706, 0xE08A1E:
                return MdPalette.rgb(0xF57C2C)
            case 0x248A3D, 0x2E9F5B: return MdPalette.rgb(0x33DD36)
            case 0xE8F8EC: return MdPalette.rgb(0x454752)
            default: return MdPalette.rgb(hex)
            }
        }
    }

    func mdCGColor(in appearance: NSAppearance) -> CGColor {
        if #available(macOS 11, *) {
            var resolved: CGColor?
            appearance.performAsCurrentDrawingAppearance { resolved = self.cgColor }
            if let resolved = resolved { return resolved }
        }
        let previous = NSAppearance.current
        NSAppearance.current = appearance
        defer { NSAppearance.current = previous }
        return cgColor
    }
}

class MdPaletteView: NSView {
    var paletteBackground: NSColor? { didSet { refreshPalette() } }
    var paletteBorder: NSColor? { didSet { refreshPalette() } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshPalette()
    }

    private func refreshPalette() {
        layer?.backgroundColor = paletteBackground?.mdCGColor(in: effectiveAppearance)
        layer?.borderColor = paletteBorder?.mdCGColor(in: effectiveAppearance)
    }
}

// A captcha is the only custom-painted native button.
final class MdPaletteButton: NSButton {
    var paletteBackground: NSColor? { didSet { refreshPalette() } }
    var paletteBorder: NSColor? { didSet { refreshPalette() } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshPalette()
    }

    private func refreshPalette() {
        layer?.backgroundColor = paletteBackground?.mdCGColor(in: effectiveAppearance)
        layer?.borderColor = paletteBorder?.mdCGColor(in: effectiveAppearance)
    }
}
