#if os(iOS)
import SwiftUI
import iPocketTubeCore

struct FilterChip: View {
    let label: LocalizedStringKey
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
            Button(action: onRemove) {
                Image(systemName: AppSymbol.xmark)
                    .font(.caption2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.tint.opacity(0.15), in: Capsule())
        .foregroundStyle(.tint)
    }
}

struct SearchFilterSheet: View {
    @Environment(SettingsStore.self) var store
    let current: SearchFilter
    let onApply: (SearchFilter) -> Void

    @State private var draft: SearchFilter
    @Environment(\.dismiss) private var dismiss

    init(current: SearchFilter, onApply: @escaping (SearchFilter) -> Void) {
        self.current = current
        self.onApply = onApply
        _draft = State(initialValue: current)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Сортировать по") {
                    Picker("Сортировка", selection: $draft.sortOrder) {
                        ForEach(SearchFilter.SortOrder.allCases, id: \.self) { order in
                            Text(LocalizedStringKey(order.label)).tag(order)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .onChange(of: draft.sortOrder) { _, _ in
                        iPocketTubeHaptics.shared.perform(.filterChange)
                    }
                }

                Section("Дата публикации") {
                    Picker("Дата публикации", selection: $draft.uploadDate) {
                        ForEach(SearchFilter.UploadDate.allCases, id: \.self) { date in
                            Text(LocalizedStringKey(date.label)).tag(date)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .onChange(of: draft.uploadDate) { _, _ in
                        iPocketTubeHaptics.shared.perform(.filterChange)
                    }
                }

                Section(String(localized: "search.filter.type", bundle: .module)) {
                    Picker(String(localized: "search.filter.type", bundle: .module), selection: $draft.type) {
                        ForEach(SearchFilter.VideoType.allCases, id: \.self) { type in
                            Text(LocalizedStringKey(type.label)).tag(type)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .onChange(of: draft.type) { _, _ in
                        iPocketTubeHaptics.shared.perform(.filterChange)
                    }
                }

                Section("Длительность") {
                    Picker("Длительность", selection: $draft.duration) {
                        ForEach(SearchFilter.Duration.allCases, id: \.self) { dur in
                            Text(LocalizedStringKey(dur.label)).tag(dur)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .onChange(of: draft.duration) { _, _ in
                        iPocketTubeHaptics.shared.perform(.filterChange)
                    }
                }
            }
            .navigationTitle("Фильтры поиска")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        iPocketTubeHaptics.shared.perform(.primaryAction)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Применить") {
                        iPocketTubeHaptics.shared.perform(.filterApply)
                        onApply(draft)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Сбросить") {
                        iPocketTubeHaptics.shared.perform(.settingsReset)
                        draft = .default
                    }
                        .disabled(draft.isDefault)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("search.filterSheet")
    }
}
#endif
