import MeetingCore
import SwiftUI

@MainActor
struct SubtitleTranslationSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SubtitleStore

    @State private var endpoint: String
    @State private var model: String
    @State private var apiKey: String
    @State private var useOpenCodeGo: Bool
    private let goConfiguration: SubtitleTranslationConfiguration?

    init(store: SubtitleStore) {
        self.store = store
        let configuration = store.translationConfiguration
        goConfiguration = SubtitleTranslationConfiguration.openCodeGoFromPi()
        _useOpenCodeGo = State(initialValue: configuration?.usesOpenCodeGo ?? true)
        let custom = configuration?.usesOpenCodeGo == false ? configuration : nil
        _endpoint = State(initialValue: custom?.endpoint.absoluteString ?? "")
        _model = State(initialValue: custom?.model ?? "")
        _apiKey = State(initialValue: custom?.apiKey ?? "")
    }

    private var configuration: SubtitleTranslationConfiguration? {
        if useOpenCodeGo { return goConfiguration }
        return SubtitleTranslationConfiguration(endpoint: endpoint, model: model, apiKey: apiKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("字幕翻译").font(.title2.weight(.semibold))
            Form {
                Picker("翻译方式", selection: $useOpenCodeGo) {
                    Text("Apple 本地优先").tag(true)
                    Text("自定义接口").tag(false)
                }
                if useOpenCodeGo {
                    Text("在线回退与补译 · DeepSeek V4.1 Flash → Qwen3.8 Flash").font(.callout)
                    if goConfiguration == nil {
                        Text("在线回退需要本机 Pi 的 OpenCode Go 凭证。").foregroundStyle(.secondary)
                    }
                } else {
                    TextField("接口地址", text: $endpoint, prompt: Text("https://…/v1/chat/completions"))
                    TextField("模型名称", text: $model)
                    SecureField("API 密钥（按服务要求填写）", text: $apiKey)
                }
            }
            Text(useOpenCodeGo
                 ? "已安装系统语言包时，新句优先在本机翻译。在线回退或补译会发送相关字幕及近期上下文。"
                 : "需要翻译的字幕及近期上下文会发送到所选接口。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    store.configureTranslation(store.state.translationMode, using: configuration)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!useOpenCodeGo && configuration == nil)
            }
        }
        .padding(24)
        .frame(width: 505)
    }
}
