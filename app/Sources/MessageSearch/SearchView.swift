import SwiftUI
import AppKit

/// Height of the results stack, reported up from inside the ScrollView.
private struct ListHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct SearchView: View {
    @ObservedObject var vm: SearchViewModel
    @ObservedObject var server: ServerManager
    @FocusState private var fieldFocused: Bool
    @State private var listHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            searchField
            if showsBody {
                Divider().opacity(0.6)
                bodyContent
            }
        }
        .frame(width: Config.popupWidth)
        // Every subview below has a determinate height (the results ScrollView is
        // explicitly sized from its measured content), so pinning the vertical axis to
        // the ideal height makes the whole card's intrinsic size exact. The window then
        // tracks it via NSHostingController's .preferredContentSize sizing option —
        // without this the card would be squeezed to whatever height the window
        // happens to have, and a ScrollView reports no intrinsic height at all.
        .fixedSize(horizontal: false, vertical: true)
        .background(BlurBackground())
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .onAppear { focusSoon() }
        .onChange(of: vm.focusToken) { _ in focusSoon() }
    }

    // MARK: - Field

    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(placeholder, text: $vm.query)
                .textFieldStyle(.plain)
                .font(.system(size: 21, weight: .regular))
                .focused($fieldFocused)
                // Deliberately NOT .disabled while the model loads: a disabled
                // TextField cannot take first responder, so the very first hotkey press
                // (which lands during the ~8s model load) would open a popup you can't
                // type into. Typing is accepted immediately; SearchViewModel holds the
                // request back until /health reports ready, then runs it.
                .onSubmit { vm.activateSelection() }

            if vm.isSearching {
                ProgressView().controlSize(.small)
            } else if !vm.query.isEmpty {
                Button {
                    vm.query = ""
                    fieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
    }

    private var placeholder: String {
        server.state.isReady ? "Search your messages…" : "Type while the model loads…"
    }

    // MARK: - Body

    private var showsBody: Bool {
        if !server.state.isReady { return true }
        if vm.errorMessage != nil { return true }
        if !vm.results.isEmpty { return true }
        if vm.hasSearched { return true }
        return false
    }

    @ViewBuilder
    private var bodyContent: some View {
        switch server.state {
        case .idle, .launching:
            statusRow(icon: "hourglass", title: "Starting the search server…",
                      subtitle: "Launching search_server.py", spinning: true)
        case .loading:
            statusRow(icon: "hourglass", title: "Loading the embedding model…",
                      subtitle: "all-MiniLM-L6-v2 takes about 8 seconds", spinning: true)
        case .failed(let message):
            statusRow(icon: "exclamationmark.triangle.fill", title: "Search server unavailable",
                      subtitle: message, spinning: false, tint: .orange)
        case .ready:
            readyBody
        }
    }

    @ViewBuilder
    private var readyBody: some View {
        if let error = vm.errorMessage {
            statusRow(icon: "exclamationmark.triangle.fill", title: "Search failed",
                      subtitle: error, spinning: false, tint: .orange)
        } else if vm.results.isEmpty {
            statusRow(icon: "text.magnifyingglass", title: "No matches",
                      subtitle: "Nothing in your history matched “\(vm.query)”.", spinning: false)
        } else {
            // A failed deep link is shown *above* the results rather than replacing
            // them: the search still succeeded, and the user may want another row.
            VStack(spacing: 0) {
                if let problem = vm.deeplinkError {
                    statusRow(icon: "exclamationmark.triangle.fill",
                              title: "Couldn’t open Messages",
                              subtitle: problem, spinning: false, tint: .orange)
                    Divider().opacity(0.35)
                }
                resultsList
            }
        }
    }

    private var resultsList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                // Plain VStack, not LazyVStack: at k = 10 laziness buys nothing and
                // would make the height measurement below depend on what's on screen.
                VStack(spacing: 0) {
                    ForEach(Array(vm.results.enumerated()), id: \.element.chunk_id) { index, result in
                        ResultRow(result: result, isSelected: index == vm.selection)
                            .id(result.chunk_id)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                vm.selection = index
                                vm.activate(result)
                            }
                            // Deliberately no hover-driven selection: results appearing
                            // under a stationary cursor would silently steal the
                            // keyboard selection and Enter would open the wrong row.
                            // ResultRow draws its own hover tint instead.
                        if index < vm.results.count - 1 {
                            Divider().padding(.leading, 46).opacity(0.35)
                        }
                    }
                }
                .padding(.vertical, 6)
                // A ScrollView offers its content unbounded space on the scroll axis,
                // so this measures true content height — no feedback loop with the
                // .frame(height:) below.
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: ListHeightKey.self, value: geo.size.height)
                    }
                )
            }
            .frame(height: max(1, min(listHeight, Config.popupMaxHeight)))
            .onPreferenceChange(ListHeightKey.self) { listHeight = $0 }
            .onChange(of: vm.selection) { newValue in
                guard vm.results.indices.contains(newValue) else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(vm.results[newValue].chunk_id, anchor: .center)
                }
            }
        }
    }

    private func statusRow(icon: String, title: String, subtitle: String,
                           spinning: Bool, tint: Color = .secondary) -> some View {
        HStack(spacing: 12) {
            if spinning {
                ProgressView().controlSize(.small).frame(width: 20)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(tint)
                    .frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    /// SwiftUI focus on a freshly-ordered-in borderless panel is racy — the panel has
    /// to finish becoming key before the field can be first responder. One main-queue
    /// hop plus a short retry makes it reliable.
    private func focusSoon() {
        fieldFocused = true
        DispatchQueue.main.async { fieldFocused = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { fieldFocused = true }
    }
}

// MARK: - Result row

private struct ResultRow: View {
    let result: SearchResult
    let isSelected: Bool
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: result.isGroup ? "person.2.fill" : "person.fill")
                .font(.system(size: 13))
                .foregroundStyle(isSelected ? Color.white.opacity(0.95) : Color.secondary)
                .frame(width: 22, alignment: .center)
                .padding(.top, 2)
                .help(result.isGroup ? "Group conversation" : "One-to-one conversation")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(result.chat_label)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(result.chat_kind == "group" ? "GROUP" : "1:1")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill(isSelected ? Color.white.opacity(0.22)
                                                      : Color.secondary.opacity(0.16))
                        )

                    Spacer(minLength: 4)

                    Text(result.displayDate)
                        .font(.system(size: 10.5))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }

                Text(result.snippet)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.9) : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.accentColor
                                 : (isHovering ? Color.primary.opacity(0.07) : Color.clear))
                .padding(.horizontal, 6)
        )
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Blur

private struct BlurBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
