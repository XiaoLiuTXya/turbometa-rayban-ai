/*
 * Live AI Settings View
 * 实时对话设置 - 模式选择、自定义提示词、翻译目标语言
 */

import SwiftUI

struct LiveAISettingsView: View {
    @ObservedObject var modeManager = LiveAIModeManager.shared
    @ObservedObject var providerManager = APIProviderManager.shared
    @Environment(\.dismiss) private var dismiss

    private let alibabaRealtimeModels: [(id: String, title: String, desc: String)] = [
        ("qwen3-omni-flash-realtime-2025-09-15", "qwen3-omni-flash-realtime-2025-09-15", "推荐：百炼经典实时多模态快照，兼容性最稳"),
        ("qwen3.8-omni-flash-realtime", "qwen3.8-omni-flash-realtime", "最新：Qwen 3.8 实时多模态模型"),
        ("qwen3-omni-flash-realtime", "qwen3-omni-flash-realtime", "旧版通用别名")
    ]

    var body: some View {
        NavigationView {
            List {
                // 阿里云实时对话模型选择
                if providerManager.liveAIProvider == .alibaba {
                    Section {
                        ForEach(alibabaRealtimeModels, id: \.id) { item in
                            Button {
                                providerManager.liveAIModel = item.id
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.title)
                                            .font(.system(.subheadline, design: .monospaced))
                                            .foregroundColor(.primary)
                                        Text(item.desc)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if providerManager.liveAIModel == item.id {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.blue)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("阿里云实时对话模型")
                    }
                }

                // 对话模式选择
                Section {
                    ForEach(LiveAIMode.allCases) { mode in
                        Button {
                            modeManager.setMode(mode)
                        } label: {
                            HStack {
                                Image(systemName: mode.icon)
                                    .foregroundColor(modeColor(mode))
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(mode.displayName)
                                        .foregroundColor(.primary)
                                    Text(mode.description)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                if modeManager.currentMode == mode {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.blue)
                                }
                            }
                        }
                    }
                } header: {
                    Text("liveai.settings.mode".localized)
                } footer: {
                    Text("liveai.settings.mode.footer".localized)
                }

                // 翻译目标语言（仅在翻译模式显示）
                if modeManager.currentMode == .translate {
                    Section {
                        ForEach(LiveAIModeManager.supportedLanguages, id: \.code) { language in
                            Button {
                                modeManager.setTranslateTargetLanguage(language.code)
                            } label: {
                                HStack {
                                    Text(language.name)
                                        .foregroundColor(.primary)
                                    Spacer()
                                    if modeManager.translateTargetLanguage == language.code {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.blue)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("liveai.settings.targetlanguage".localized)
                    }
                }

                // 自定义提示词（仅在自定义模式显示）
                if modeManager.currentMode == .custom {
                    Section {
                        TextEditor(text: $modeManager.customPrompt)
                            .frame(minHeight: 150)
                            .font(.body)
                    } header: {
                        Text("liveai.settings.customprompt".localized)
                    } footer: {
                        Text("liveai.settings.customprompt.footer".localized)
                    }
                }
            }
            .navigationTitle("liveai.settings".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("done".localized) {
                        dismiss()
                    }
                }
            }
        }
    }

    private func modeColor(_ mode: LiveAIMode) -> Color {
        switch mode {
        case .standard:
            return .blue
        case .museum:
            return .brown
        case .blind:
            return .purple
        case .reading:
            return .green
        case .translate:
            return .orange
        case .custom:
            return .gray
        }
    }
}
