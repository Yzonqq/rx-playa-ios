import SwiftUI

struct QueuePane: View {
    @EnvironmentObject private var player: Player
    @State private var editMode = EditMode.inactive
    @State private var showingHistory = false
    @State private var confirmClear = false

    var body: some View {
        let start = min(player.index + 1, player.queue.count)
        let count = player.queue.count - start
        let history = min(player.index, player.queue.count)
        let indices = showingHistory ? 0..<history : start..<player.queue.count
        VStack(spacing: 0) {
            header(count: count, history: history)
            if indices.isEmpty {
                empty
            } else {
                List {
                    if showingHistory {
                        ForEach(indices.reversed(), id: \.self) { position in row(position) }
                    } else {
                        ForEach(indices, id: \.self) { position in row(position) }
                            .onDelete { offsets in
                                guard valid(start: start, offsets: offsets) else { return }
                                player.editUpcoming(remove: offsets)
                            }
                            .onMove { offsets, destination in
                                guard valid(start: start, offsets: offsets), destination <= count else { return }
                                player.editUpcoming(move: (offsets, destination))
                            }
                    }
                }
                .listStyle(.plain)
                .environment(\.editMode, $editMode)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.hidden)
                .id(showingHistory)
            }
        }
        .onChange(of: player.index) { _, value in
            editMode = .inactive
            if value == 0 { showingHistory = false }
        }
        .onChange(of: count) { _, value in if value == 0 { editMode = .inactive } }
        .confirmationDialog("Очистить очередь?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Убрать все следующие треки", role: .destructive) {
                let currentStart = min(player.index + 1, player.queue.count)
                player.stopWave()
                player.editUpcoming(remove: IndexSet(integersIn: 0..<(player.queue.count - currentStart)))
            }
        } message: { Text("Текущий трек продолжит играть. RX Wave остановится.") }
    }

    private func valid(start: Int, offsets: IndexSet) -> Bool {
        start == player.index + 1 && offsets.allSatisfy { $0 >= 0 && $0 + start < player.queue.count }
    }

    private func header(count: Int, history: Int) -> some View {
        HStack(spacing: 8) {
            Menu {
                Button("Дальше · \(count)") {
                    showingHistory = false
                    editMode = .inactive
                }
                Button("Уже звучало · \(history)") {
                    showingHistory = true
                    editMode = .inactive
                }.disabled(history == 0)
                if count > 0 {
                    Button("Очистить очередь", role: .destructive) { confirmClear = true }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(showingHistory ? "Уже звучало" : "Дальше").font(.headline)
                    Text("\(showingHistory ? history : count)").font(.subheadline.monospacedDigit())
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Показать историю и действия очереди")
            Spacer(minLength: 0)
            if !showingHistory && count > 0 {
                Button(editMode.isEditing ? "Готово" : "Изменить") {
                    withAnimation(.snappy(duration: 0.22)) {
                        editMode = editMode.isEditing ? .inactive : .active
                    }
                }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: player.wave ? "waveform" : "text.line.first.and.arrowtriangle.forward")
                .font(.title2).foregroundStyle(.secondary)
            Text(player.wave ? "Подбираем треки…" : "Очередь пуста").font(.headline)
            Button(player.wave ? "Остановить RX Wave" : "Продолжить с RX Wave",
                   action: player.toggleWave)
                .buttonStyle(.bordered).frame(minHeight: 44)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func row(_ position: Int) -> some View {
        if player.queue.indices.contains(position) {
            let item = player.queue[position]
            Button {
                guard player.queue.indices.contains(position), player.queue[position].id == item.id else { return }
                player.jump(position)
                showingHistory = false
            } label: {
                HStack(spacing: 10) {
                    Art(track: item, size: 44, radius: 8)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.subheadline.weight(.semibold))
                        Text(item.artist).font(.caption).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if item.duration > 0 && !editMode.isEditing {
                        Text(minutes(item.duration)).font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary).fixedSize()
                    }
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(editMode.isEditing)
            .listRowBackground(Color.clear)
            .listRowInsets(.init(top: 5, leading: 0, bottom: 5, trailing: 0))
            .listRowSeparator(.hidden)
        }
    }
}
