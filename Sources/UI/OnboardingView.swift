import SwiftUI

struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @EnvironmentObject private var player: Player
    @AppStorage("jam.nickname") private var nickname = ""
    @State private var draft = ""
    @State private var connect = false
    @FocusState private var editing: Bool
    let finish: () -> Void

    var body: some View {
        NavigationStack {
            GeometryReader { available in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 0) {
                            if connect {
                                IconAction(title: "Назад", icon: "chevron.left") {
                                    withAnimation(reduced ? nil : .snappy) { connect = false }
                                }.background(.white.opacity(0.13), in: Circle())
                            } else {
                                Image("RXGlyph").renderingMode(.template).resizable().scaledToFit()
                                    .frame(width: 40, height: 44)
                            }
                            Spacer(minLength: 12)
                            Button("Пропустить") { editing = false; finish() }
                                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                        }
                        Spacer(minLength: 42)
                        VStack(alignment: .leading, spacing: 18) {
                            Text(connect ? "Ваша музыка" : "Добро пожаловать в RX Playa")
                                .font(.system(size: 40, weight: .heavy)).tracking(-1.2)
                                .lineSpacing(1).minimumScaleFactor(0.82)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                            if connect {
                                Text("Подключите музыкальный сервис или слушайте файлы с iPhone. Источники можно добавить позже в настройках.")
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("Как к вам обращаться?")
                                TextField("", text: $draft, prompt: Text("Ваше имя").foregroundColor(.white.opacity(0.65)))
                                    .font(.system(size: 24, weight: .semibold)).padding(.horizontal, 22)
                                    .frame(height: 64).background(.white.opacity(0.16), in: Capsule())
                                    .textContentType(.nickname).submitLabel(.next).focused($editing)
                                    .onSubmit(advance)
                                    .onChange(of: draft) { _, value in
                                        if value.count > 40 { draft = String(value.prefix(40)) }
                                    }
                                    .accessibilityLabel("Имя профиля")
                                Text("Имя появится на главной и в комнатах совместного прослушивания.")
                                    .font(.footnote).foregroundStyle(.white.opacity(0.82))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .id(connect)
                        .transition(.opacity)
                        Spacer(minLength: 36)
                        if connect {
                            NavigationLink { AccountsView() } label: {
                                pill(player.accounts.isEmpty ? "Подключить сервис" : "Мои источники", primary: true)
                            }
                            Button(action: finish) {
                                pill("Перейти на главную", primary: false)
                            }.padding(.top, 12)
                        } else {
                            Button(action: advance) { pill("Далее", primary: true) }
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 28).padding(.top, 20).padding(.bottom, 22)
                    .frame(maxWidth: 520, minHeight: available.size.height, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
            }
            .foregroundStyle(.white)
            .tint(.white)
            .background {
                ZStack {
                    LinearGradient(colors: [Color(rgb: 0xff1e3c), Color(rgb: 0xc2185b), Color(rgb: 0x4a1c8c)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    RadialGradient(colors: [Color(rgb: 0xff8f3d), .clear],
                                   center: connect ? .topLeading : .topTrailing, startRadius: 0, endRadius: 440)
                    LinearGradient(colors: [.clear, .black.opacity(0.48)], startPoint: .top, endPoint: .bottom)
                }.ignoresSafeArea()
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear { if draft.isEmpty { draft = nickname } }
        }
        .modifier(PlaybackAlert(active: true))
    }

    private func advance() {
        nickname = draft.trimmed
        editing = false
        withAnimation(reduced ? nil : .easeInOut(duration: 0.26)) { connect = true }
    }

    private func pill(_ text: String, primary: Bool) -> some View {
        Text(text).font(.headline).multilineTextAlignment(.center)
            .foregroundStyle(primary ? Color.black : Color.white)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(primary ? Color.white : Color.white.opacity(0.16), in: Capsule())
    }
}
