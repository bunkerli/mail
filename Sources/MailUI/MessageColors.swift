import MailPresentation
import SwiftUI
import WebKit

extension MessageColors {
    var title: String {
        switch self {
        case .original: "Original"
        case .adjusted: "Adjusted"
        case .inverted: "Inverted"
        }
    }
}

/// For the View menu, and for the menu above a message on iPhone and iPad.
struct MessageColorsPicker: View {
    @Binding var colors: MessageColors

    var body: some View {
        Picker("Message Colors in Dark Mode", selection: $colors) {
            ForEach(MessageColors.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
    }
}

/// How a message's page is drawn. Plain text has no colors of its own and follows the system.
enum MessageLook {
    case system, original, adjusted, inverted

    init(isOnWhite: Bool, isDark: Bool, colors: MessageColors) {
        guard isOnWhite else { self = .system; return }
        self = switch colors {
        case .adjusted where isDark: .adjusted
        case .inverted where isDark: .inverted
        default: .original
        }
    }

    var isDarkened: Bool { self == .adjusted || self == .inverted }

    /// On a white page, WebKit must not tell the message that the system is dark. Its own dark styles would make
    /// the text white. With adjusted colors it may, because what isn't dark or readable then gets corrected.
    var isLight: Bool { self == .original || self == .inverted }

    /// Our own scripts, in a world that the message can't reach. WebKit runs them in its own process, so a long
    /// message doesn't hold up the app. Nothing is drawn in between, so a light page never flashes up.
    @MainActor func scripts(showsRemoteImages: Bool) -> [WKUserScript] {
        guard isDarkened else { return [] }
        let start = Self.cover + (self == .inverted ? "style.insertRule(`\(Self.page)`);style.insertRule(`\(Self.pictures)`);" : "")
        let end = "(\(Self.darken))(\(self == .inverted), \(showsRemoteImages));"
        return [(start, WKUserScriptInjectionTime.atDocumentStart), (end, .atDocumentEnd)].map {
            WKUserScript(source: $0.0, injectionTime: $0.1, forMainFrameOnly: true, in: .defaultClient)
        }
    }

    /// Keeps the message out of sight until its colors are known.
    private static let cover = """
        var style = new CSSStyleSheet(), cover = new CSSStyleSheet();
        cover.replaceSync('html{background:#1f1f1f!important}body{opacity:0!important}');
        document.adoptedStyleSheets = [style, cover];
        """
    private static let page = "html{filter:invert(.88) hue-rotate(180deg)}"
    /// The reverse, so that pictures look almost as they were.
    private static let pictures = "img{filter:invert(1) hue-rotate(180deg) contrast(1.316)!important}"

    /// Makes pale backgrounds dark, and then lightens text until it's readable there. Strong colors stay, and so
    /// does everything on a picture. Reads all of it before changing anything, so that it's laid out only once.
    private static let darken = #"""
        (inverts, showsRemoteImages) => {
            cover.replaceSync('');
            const parse = text => {
                let m = /^rgba?\(([^()]+)\)$/.exec(text), scale = 255;
                if (!m) { m = /^color\(srgb ([^()]+)\)$/.exec(text); scale = 1; }
                const n = m?.[1].split(/[\s,\/]+/).map(Number);
                return n && n.length >= 3 && n.every(Number.isFinite) ? [n[0] / scale, n[1] / scale, n[2] / scale, n[3] ?? 1] : null;
            };
            const css = c => `rgba(${c.slice(0, 3).map(x => Math.round(Math.min(1, Math.max(0, x)) * 255)).join()},${c[3]})`;
            const toHSL = ([r, g, b]) => {
                const max = Math.max(r, g, b), min = Math.min(r, g, b), d = max - min, l = (max + min) / 2;
                const h = !d ? 0 : max == r ? ((g - b) / d + 6) % 6 : max == g ? (b - r) / d + 2 : (r - g) / d + 4;
                return [h, d ? d / (1 - Math.abs(2 * l - 1)) : 0, l, d];
            };
            const fromHSL = (h, s, l, a) => {
                const c = (1 - Math.abs(2 * l - 1)) * s, x = c * (1 - Math.abs(h % 2 - 1)), m = l - c / 2;
                return [...[[c, x, 0], [x, c, 0], [0, c, x], [0, x, c], [x, 0, c], [c, 0, x]][Math.floor(h) % 6].map(v => v + m), a];
            };
            const luminance = c => {
                const [r, g, b] = c.map(v => v <= .04045 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4);
                return .2126 * r + .7152 * g + .0722 * b;
            };
            const contrast = (a, b) => {
                const x = luminance(a), y = luminance(b);
                return (Math.max(x, y) + .05) / (Math.min(x, y) + .05);
            };
            const over = (top, under) => under.map((v, i) => i == 3 ? 1 : top[i] * top[3] + v * (1 - top[3]));
            const background = c => {
                const [h, s, l, strength] = toHSL(c);
                return l >= .75 || l > .6 && strength <= .35 ? fromHSL(h, s * .5, .12 + (1 - l) * .6, c[3]) : c;
            };
            const readable = (c, on, least) => {
                let [h, s, l] = toHSL(c);
                const step = luminance(on) < .18 ? .04 : -.04;
                while (contrast(c, on) < least && l > 0 && l < 1) c = fromHSL(h, s, l = Math.min(1, Math.max(0, l + step)), 1);
                return c;
            };
            const text = (c, on) => {
                const [h, s, l] = toHSL(c);
                return readable(l < .65 ? fromHSL(h, s, Math.max(.62, .92 - l * .6), 1) : c, on, 4.5);
            };
            const border = c => {
                const [h, s, l, strength] = toHSL(c);
                return l < .4 && strength <= .35 ? fromHSL(h, s, Math.min(.75, 1 - l), c[3]) : background(c);
            };

            // What's behind each element, as it was and as it will be, and the color that its text will have.
            const places = new Map(), changes = [], white = [1, 1, 1, 1];
            for (const element of [document.documentElement, ...document.querySelectorAll('body, body *')]) {
                try {
                    if (element.ownerSVGElement) continue;
                    const style = getComputedStyle(element), around = places.get(element.parentElement) ?? { was: white, now: white };
                    let { was, now, onPicture } = around;
                    const set = [], own = parse(style.backgroundColor), image = style.backgroundImage;
                    if (image.includes('url(') && (showsRemoteImages || !/url\(["']?https?:/i.test(image))) {
                        if (own) was = over(own, was);
                        [now, onPicture] = [was, true];
                    } else {
                        if (own?.[3] > 0) {
                            const changed = background(own);
                            if (changed != own) set.push(['background-color', css(changed)]);
                            if (own[3] == 1) onPicture = false;
                            [was, now] = [over(own, was), over(changed, now)];
                        }
                        if (image.includes('gradient(')) {
                            const first = parse(/rgba?\([^()]+\)/.exec(image)?.[0] ?? '');
                            if (first) [was, now] = [over(first, was), over(background(first), now)];
                            set.push(['background-image', image.replace(/rgba?\([^()]+\)/g, c => css(background(parse(c) ?? white)))]);
                        }
                    }
                    const isChanged = css(was) != css(now), before = parse(style.color);
                    let color = around.color;
                    if (before) {
                        const after = onPicture ? before : isChanged ? text(before, now) : contrast(before, now) < 2 ? readable(before, now, 4.5) : before;
                        color = css(after);
                        if (after != before || color != around.color) set.push(['color', color]);
                    }
                    if (isChanged || around.isChanged) for (const side of ['top', 'right', 'bottom', 'left']) {
                        if (style.getPropertyValue(`border-${side}-width`) == '0px') continue;
                        const c = parse(style.getPropertyValue(`border-${side}-color`));
                        if (c) set.push([`border-${side}-color`, css(border(c))]);
                    }
                    places.set(element, { was, now, onPicture, color, isChanged });
                    if (!inverts) changes.push([element, set]);
                    // A dark logo may be see-through. So pictures keep what was behind them, but not the empty ones that only take up space.
                    if ((isChanged || inverts) && !onPicture && /^(img|svg)$/i.test(element.tagName)) {
                        const back = () => {
                            if (element.naturalWidth <= 2 || element.naturalHeight <= 2) return;
                            element.style.setProperty('background-color', css(was), 'important');
                        };
                        if (element.complete === false) element.addEventListener('load', back); else changes.push([element, [], back]);
                    }
                } catch {}  // A form can have fields named like what's used here.
            }
            for (const [element, set, then] of changes) {
                try {
                    for (const [name, value] of set) element.style.setProperty(name, value, 'important');
                    then?.();
                } catch {}
            }
        }
        """#
}
