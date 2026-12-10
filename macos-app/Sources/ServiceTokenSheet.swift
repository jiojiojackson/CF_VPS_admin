import Combine
import SwiftUI

@MainActor
final class ServiceTokenFormModel: ObservableObject {
    @Published var clientId: String = ""
    @Published var clientSecret: String = ""
    @Published var revealSecret: Bool = false
    private var loaded = false

    func loadIfNeeded(from token: CloudflareServiceToken) {
        guard !loaded else { return }
        loaded = true
        clientId = token.clientId
        clientSecret = token.clientSecret
    }
}

struct ServiceTokenSheet: View {
    @ObservedObject var vm: AdminViewModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = ServiceTokenFormModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.orange, Color.amberOrOrange],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 34, height: 34)
                    Image(systemName: "key.shield.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("统一 Cloudflare Service Token")
                        .font(.title3.weight(.semibold))
                    Text("用于所有主机的 Cloudflare Access SSH / RDP 零信任服务令牌验证")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)

            Divider()

            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Client ID (CF-Access-Client-Id)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("例如 1234567890abcdef1234567890abcdef.access", text: $form.clientId)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Client Secret (CF-Access-Client-Secret)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                form.revealSecret.toggle()
                            } label: {
                                Label(form.revealSecret ? "隐藏" : "显示", systemImage: form.revealSecret ? "eye.slash" : "eye")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                        }

                        if form.revealSecret {
                            TextField("输入 Cloudflare Access Service Token Secret", text: $form.clientSecret)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        } else {
                            SecureField("输入 Cloudflare Access Service Token Secret", text: $form.clientSecret)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                } header: {
                    Text("Access Service Token 凭据")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("• 凭据以 0600 权限保存在本机用户目录，并自动注入到 Ansible、一键 SSH 终端及一键 RDP 隧道。")
                        Text("• 环境变量通过 TUNNEL_SERVICE_TOKEN_ID 与 TUNNEL_SERVICE_TOKEN_SECRET 传递，不会暴露在命令行参数中。")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("清空凭据", role: .destructive) {
                    form.clientId = ""
                    form.clientSecret = ""
                    vm.saveServiceToken(CloudflareServiceToken())
                    dismiss()
                }
                .disabled(form.clientId.isEmpty && form.clientSecret.isEmpty)

                Spacer()

                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("保存配置") {
                    vm.saveServiceToken(CloudflareServiceToken(
                        clientId: form.clientId,
                        clientSecret: form.clientSecret
                    ))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    form.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    form.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 560, height: 380)
        .onAppear {
            form.loadIfNeeded(from: vm.serviceToken)
        }
    }
}

private extension Color {
    static var amberOrOrange: Color {
        Color(red: 0.96, green: 0.52, blue: 0.12)
    }
}
