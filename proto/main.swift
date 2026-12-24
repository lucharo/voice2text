import AppKit
import SwiftUI

// Mock-ups of the menu at twice its real size, so a 1x screen gives a 2x picture.
let k: CGFloat = 2
let icon = NSImage(contentsOfFile: CommandLine.arguments[2])!
let option = CommandLine.arguments[1]
func f(_ size: CGFloat, _ w: Font.Weight = .regular) -> Font { .system(size: size * k, weight: w) }

struct Sym: View {
    let name: String; var size: CGFloat = 13; var weight: Font.Weight = .regular
    var body: some View { Image(systemName: name).font(f(size, weight)) }
}
struct Switch: View {
    var on = true
    var body: some View {
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule().fill(on ? Color.accentColor : Color.primary.opacity(0.18))
            Capsule().fill(.white).shadow(color: .black.opacity(0.2), radius: k).frame(width: 21 * k, height: 14 * k).padding(1.5 * k)
        }.frame(width: 35 * k, height: 17 * k)
    }
}
/// The panel's ground: the system's glass, with the menu's shadow.
struct Panel<C: View>: View {
    let width: CGFloat; @ViewBuilder let content: C
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18 * k, style: .continuous)
        content.frame(width: width * k)
            .background(shape.fill(scheme == .dark ? Color(white: 0.10).opacity(0.42) : Color.white.opacity(0.38)))
            .glassEffect(.regular, in: shape)
            .overlay(shape.strokeBorder(Color.white.opacity(scheme == .dark ? 0.14 : 0.5), lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 18 * k, y: 8 * k)
    }
}
struct Rule: View { var body: some View { Rectangle().fill(Color.primary.opacity(0.09)).frame(height: k * 0.75) } }
struct Card<C: View>: View {
    var pad: CGFloat = 11; @ViewBuilder let content: C
    var body: some View {
        content.padding(pad * k)
            .background(RoundedRectangle(cornerRadius: 12 * k, style: .continuous).fill(Color.primary.opacity(0.06)))
    }
}
struct AppIcon: View {
    var size: CGFloat = 32
    var body: some View { Image(nsImage: icon).resizable().interpolation(.high).frame(width: size * k, height: size * k)
        .overlay(RoundedRectangle(cornerRadius: size * 0.2 * k, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 1).padding(size * 0.09 * k)) }
}
struct Head: View {
    var body: some View {
        HStack(spacing: 10 * k) {
            AppIcon(size: 34)
            VStack(alignment: .leading, spacing: 1 * k) {
                Text("Ready").font(f(14, .semibold))
                Text("Hold Fn to dictate").font(f(11.5)).foregroundStyle(.secondary)
            }
            Spacer(); Switch()
        }
    }
}

// A. The menu you have, tidied: one symbol per row, values on the right, rare things under More.
struct Tidy: View {
    func row(_ s: String, _ t: String, _ v: String = "", chevron: Bool = false, key: String = "", hot: Bool = false) -> some View {
        HStack(spacing: 9 * k) {
            Sym(name: s, size: 13).frame(width: 18 * k).foregroundStyle(hot ? Color.white : .secondary)
            Text(t).font(f(13)).lineLimit(1)
            Spacer(minLength: 12 * k)
            if !v.isEmpty { Text(v).font(f(12)).foregroundStyle(hot ? Color.white.opacity(0.85) : .secondary).lineLimit(1) }
            if !key.isEmpty { Text(key).font(f(12)).foregroundStyle(hot ? Color.white.opacity(0.85) : Color.secondary.opacity(0.7)) }
            if chevron { Sym(name: "chevron.right", size: 9, weight: .semibold).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, 9 * k).frame(height: 27 * k)
        .foregroundStyle(hot ? Color.white : .primary)
        .background(RoundedRectangle(cornerRadius: 8 * k, style: .continuous).fill(hot ? Color.accentColor : .clear))
    }
    var body: some View {
        Panel(width: 292) {
            VStack(spacing: 0) {
                Head().padding(.horizontal, 9 * k).padding(.vertical, 8 * k)
                Rule().padding(.horizontal, 9 * k).padding(.vertical, 5 * k)
                row("doc.on.doc", "Copy Last Dictation", key: "⌘C", hot: true)
                row("clock", "History", key: "⌘Y")
                row("character.book.closed", "Dictionary")
                Rule().padding(.horizontal, 9 * k).padding(.vertical, 5 * k)
                row("waveform", "Speech", "Parakeet v3", chevron: true)
                row("sparkles", "Cleanup", "Off", chevron: true)
                row("mic", "Microphone", "MacBook Pro", chevron: true)
                row("capsule", "Pill", "Near the cursor", chevron: true)
                Rule().padding(.horizontal, 9 * k).padding(.vertical, 5 * k)
                row("gearshape", "Settings…", key: "⌘,")
                row("ellipsis", "More", chevron: true)
                row("power", "Quit", key: "⌘Q")
            }.padding(7 * k)
        }
    }
}

// B. A control panel, as Control Centre: tiles that show what is chosen and change it.
struct Control: View {
    func tile(_ s: String, _ t: String, _ v: String) -> some View {
        Card {
            HStack(spacing: 9 * k) {
                Sym(name: s, size: 14, weight: .medium).frame(width: 30 * k, height: 30 * k)
                    .background(RoundedRectangle(cornerRadius: 9 * k, style: .continuous).fill(Color.primary.opacity(0.09)))
                VStack(alignment: .leading, spacing: 1 * k) {
                    Text(t).font(f(11)).foregroundStyle(.secondary)
                    Text(v).font(f(12.5, .semibold)).lineLimit(1).minimumScaleFactor(0.9)
                }
                Spacer(minLength: 0)
            }
        }
    }
    func foot(_ s: String, _ t: String) -> some View {
        VStack(spacing: 4 * k) { Sym(name: s, size: 15); Text(t).font(f(10.5)).foregroundStyle(.secondary) }.frame(maxWidth: .infinity)
    }
    var body: some View {
        Panel(width: 320) {
            VStack(spacing: 8 * k) {
                Card { Head() }
                Card {
                    HStack(alignment: .top, spacing: 10 * k) {
                        VStack(alignment: .leading, spacing: 4 * k) {
                            Text("Last dictation · 2 min ago").font(f(11)).foregroundStyle(.secondary)
                            Text("My kite is flying over the blue lake, and the wind is just right.").font(f(13)).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        Sym(name: "doc.on.doc", size: 13).frame(width: 28 * k, height: 28 * k)
                            .background(RoundedRectangle(cornerRadius: 8 * k, style: .continuous).fill(Color.primary.opacity(0.09)))
                    }
                }
                HStack(spacing: 8 * k) { tile("waveform", "Speech", "Parakeet v3"); tile("sparkles", "Cleanup", "Off") }
                HStack(spacing: 8 * k) { tile("mic.fill", "Microphone", "MacBook Pro"); tile("capsule.fill", "Pill", "Near cursor") }
                HStack(spacing: 0) {
                    foot("clock", "History"); foot("character.book.closed", "Dictionary"); foot("gearshape", "Settings"); foot("ellipsis.circle", "More")
                }.padding(.top, 5 * k).padding(.bottom, 3 * k)
            }.padding(10 * k)
        }
    }
}

// C. Your words first: the last few dictations, a click copies one; everything else is one line at the bottom.
struct Words: View {
    func item(_ app: String, _ path: String, _ time: String, _ text: String, hot: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10 * k) {
            Image(nsImage: NSImage(contentsOfFile: "/tmp/icons/\(app).png") ?? NSImage()).resizable().frame(width: 24 * k, height: 24 * k)
            VStack(alignment: .leading, spacing: 2 * k) {
                HStack { Text(app).font(f(11, .medium)); Spacer(); Text(hot ? "Click to copy" : time).font(f(11)) }.foregroundStyle(.secondary)
                Text(text).font(f(13)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 9 * k).padding(.vertical, 8 * k)
        .background(RoundedRectangle(cornerRadius: 11 * k, style: .continuous).fill(Color.primary.opacity(hot ? 0.08 : 0)))
    }
    var body: some View {
        Panel(width: 330) {
            VStack(spacing: 0) {
                HStack(spacing: 8 * k) {
                    Sym(name: "waveform", size: 14, weight: .semibold)
                    Text("Ready").font(f(13, .semibold))
                    Text("Hold Fn to dictate").font(f(12)).foregroundStyle(.secondary)
                    Spacer(); Switch()
                }.padding(.horizontal, 9 * k).padding(.top, 6 * k).padding(.bottom, 10 * k)
                item("Notes", "/System/Applications/Notes.app", "2 min", "My kite is flying over the blue lake, and the wind is just right.", hot: true)
                item("Mail", "/System/Applications/Mail.app", "14 min", "Thanks, Tuesday at ten works for me.")
                item("Messages", "/System/Applications/Messages.app", "1 h", "Running five minutes late, start without me and I will catch up when I am there.")
                Rule().padding(.horizontal, 9 * k).padding(.top, 7 * k).padding(.bottom, 8 * k)
                HStack(spacing: 14 * k) {
                    Text("Parakeet v3 · Cleanup off").font(f(11.5)).foregroundStyle(.secondary)
                    Spacer()
                    Sym(name: "clock", size: 14); Sym(name: "character.book.closed", size: 14); Sym(name: "gearshape", size: 14)
                }.padding(.horizontal, 9 * k).padding(.bottom, 5 * k)
            }.padding(8 * k)
        }
    }
}

struct Scene: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack(alignment: .top) {
            LinearGradient(colors: dark ? [Color(red: 0.10, green: 0.14, blue: 0.22), Color(red: 0.20, green: 0.27, blue: 0.36)]
                                        : [Color(red: 0.62, green: 0.74, blue: 0.86), Color(red: 0.84, green: 0.89, blue: 0.93)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 5 * k) {
                HStack(spacing: 15 * k) {
                    Spacer()
                    Sym(name: "waveform", size: 14, weight: .medium).padding(.horizontal, 8 * k).frame(height: 21 * k)
                        .background(Capsule().fill(Color.primary.opacity(0.14)))
                    Sym(name: "wifi", size: 13, weight: .medium); Text("Thu 24 Dec  10:20").font(f(13, .medium))
                }.padding(.horizontal, 14 * k).frame(height: 25 * k).foregroundStyle(dark ? .white : .black)
                switch option { case "A": AnyView(Tidy()); case "B": AnyView(Control()); default: AnyView(Words()) }
            }
        }.ignoresSafeArea()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var windows: [NSWindow] = []
for (i, name) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
    let w = NSWindow(contentRect: NSRect(x: CGFloat(i) * 760, y: 0, width: 760, height: NSScreen.main!.frame.height),
                     styleMask: .borderless, backing: .buffered, defer: false)
    w.appearance = NSAppearance(named: name); w.level = .screenSaver
    w.contentView = NSHostingView(rootView: Scene().environment(\.colorScheme, i == 0 ? .light : .dark))
    w.orderFrontRegardless(); windows.append(w)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 2) { FileManager.default.createFile(atPath: CommandLine.arguments[3], contents: nil) }
app.run()
