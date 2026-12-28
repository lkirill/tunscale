import SwiftUI

struct PageTitle: View {
    let title: String
    var backTitle = "Back"
    let back: () -> Void

    var body: some View {
        Text(title)
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1).truncationMode(.middle).padding(.horizontal, 34)
            .frame(maxWidth: .infinity, minHeight: 30)
            .overlay(alignment: .leading) {
                Button(action: back) {
                    Image(systemName: "chevron.left").font(.system(size: 14, weight: .medium))
                        .frame(width: 32, height: 30).contentShape(.rect)
                }
                .buttonStyle(.plain).help(backTitle).accessibilityLabel(backTitle)
            }
    }
}

struct PanelSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.top, 9).padding(.bottom, 3)
            content
        }
    }
}

struct PanelLine<Content: View>: View {
    let title: String
    var symbol: String? = nil
    var logo: VPNLogo? = nil
    var color: Color = .secondary
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) {
            if let logo { logo.scaleEffect(0.86).frame(width: 17).foregroundStyle(.secondary).accessibilityHidden(true) }
            if let symbol { Tile(symbol: symbol, color: color) }
            Text(title).layoutPriority(1).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            content
        }
        .padding(.horizontal, 8).frame(minHeight: 31).contentShape(.rect)
    }
}

struct ValueLine: View {
    let title: String
    let value: String
    var body: some View {
        PanelLine(title: title) {
            Text(value).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1)
                .truncationMode(.middle).help(value)
        }
    }
}

struct ToggleRow: View {
    let title: String
    let isOn: Bool
    let set: @MainActor (Bool) -> Void
    var body: some View {
        PanelLine(title: title) {
            Toggle(title, isOn: Binding(get: { isOn }, set: set)).toggleStyle(.switch).labelsHidden()
        }
    }
}

struct LinkRow: View {
    let title: String
    var detail = ""
    var symbol: String? = nil
    var logo: VPNLogo? = nil
    var indicator: Color? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            PanelLine(title: title, symbol: symbol, logo: logo) {
                if let indicator { Circle().fill(indicator).frame(width: 6, height: 6) }
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

struct PanelAction: View {
    let title: String
    let symbol: String
    var destructive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 17)
                Text(title)
            }
                .foregroundStyle(destructive ? Color.red : .primary)
                .frame(maxWidth: .infinity, minHeight: 31, alignment: .leading)
                .padding(.horizontal, 8).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// Keep a single native input for paste, autofill, and challenges of any length.
struct CodeField: View {
    @Binding var code: String
    let focusOnShow: Bool
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let digits = Array(code)
        let segmented = digits.count <= 6 && digits.allSatisfy(\.isNumber)
        TextField("", text: $code)
            .accessibilityLabel("One-time code")
            .textContentType(.oneTimeCode)
            .textFieldStyle(.plain)
            .font(.system(size: 16, weight: .medium, design: .monospaced))
            .multilineTextAlignment(.center)
            .focused($focused)
            .onAppear { if focusOnShow { focused = true } }
            .onSubmit(submit)
            .frame(height: 34)
            .contentShape(.rect)
            .simultaneousGesture(TapGesture().onEnded { focused = true })
            .opacity(segmented ? 0.02 : 1)
            .background(.secondary.opacity(segmented ? 0 : 0.09), in: .rect(cornerRadius: 8))
            .overlay {
                if segmented {
                    HStack(spacing: 6) {
                        ForEach(0..<6, id: \.self) { i in
                            let active = focused && i == min(digits.count, 5)
                            Text(i < digits.count ? String(digits[i]) : "·")
                                .font(.system(size: 16, weight: .medium, design: .monospaced))
                                .foregroundStyle(i < digits.count ? Color.primary : .secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.secondary.opacity(0.06), in: .rect(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(active ? Palette.link : Color.secondary.opacity(0.22)))
                        }
                    }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
    }
}
