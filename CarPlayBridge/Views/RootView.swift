//
//  RootView.swift
//  CarPlayBridge
//
//  一屏搞定：填车机 IP → 开录屏 → 看状态。故意不做花活，联调时看得清就行。
//

import SwiftUI

struct RootView: View {
    @EnvironmentObject private var bridge: BridgeController

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    statusRow
                    previewCard
                    mirrorCard
                    connectionCard
                    statsCard
                    logCard
                }
                .padding(14)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(red: 0.05, green: 0.06, blue: 0.08).ignoresSafeArea())
            .navigationTitle("车机镜子")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - 状态

    private var statusRow: some View {
        HStack(spacing: 10) {
            statusPill(title: "录屏",
                       value: bridge.captureState,
                       ok: bridge.recordingFresh)
            statusPill(title: "车机",
                       value: bridge.dashState,
                       ok: bridge.dashState.contains("投屏"))
        }
    }

    private func statusPill(title: String, value: String, ok: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
            HStack(spacing: 6) {
                Circle()
                    .fill(ok ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(value)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 预览

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("车机画面预览")
                    .font(.footnote.weight(.semibold))
                Spacer()
                Text("\(BridgeShared.targetWidth)×\(BridgeShared.targetHeight)")
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black)
                if let image = bridge.preview {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "rectangle.on.rectangle.slash")
                            .font(.title2)
                        Text("还没有帧")
                            .font(.caption)
                    }
                    .foregroundColor(.secondary)
                }
            }
            .aspectRatio(CGFloat(BridgeShared.targetWidth) / CGFloat(BridgeShared.targetHeight),
                         contentMode: .fit)
            Text("录屏期间本 App 在后台，预览是扩展每秒落的一张快照，回到前台才刷新。")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 录屏

    private var mirrorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("屏幕镜像")
                .font(.footnote.weight(.semibold))

            HStack(spacing: 12) {
                BroadcastPickerView()
                    .frame(width: 46, height: 46)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text("① 点左边的录制图标")
                        .font(.footnote.weight(.medium))
                    Text("② 选「车机镜子」并开始 ③ 切到高德，手机横过来")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            Divider().overlay(Color.white.opacity(0.08))

            Picker("比例", selection: Binding(get: { bridge.fitMode },
                                           set: { bridge.apply(fitMode: $0) })) {
                ForEach(FitMode.allCases, id: \.self) { m in
                    Text(m.label).tag(m)
                }
            }
            .pickerStyle(.segmented)

            Picker("旋转", selection: Binding(get: { bridge.rotation },
                                           set: { bridge.rotation = $0; bridge.applyMirrorSettings() })) {
                ForEach(BridgeController.Rotation.allCases, id: \.self) { r in
                    Text(r.label).tag(r)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Text("抓屏上限")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Stepper("\(bridge.maxFPS) fps",
                        value: Binding(get: { bridge.maxFPS },
                                       set: { bridge.maxFPS = $0; bridge.applyMirrorSettings() }),
                        in: 4...30)
                    .font(.caption.monospaced())
            }

            HStack {
                Text("JPEG 质量")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Slider(value: Binding(get: { bridge.jpegQuality },
                                      set: { bridge.jpegQuality = $0; bridge.applyMirrorSettings() }),
                       in: 0.4...0.9)
                Text(String(format: "%.2f", bridge.jpegQuality))
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            }

            Text("参数改动会立刻写进共享配置，但扩展只在开始录屏时读一次——改完重开录屏才生效。")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 车机连接

    private var connectionCard: some View {
        VStack(spacing: 10) {
            fieldRow(title: "车机地址", text: $bridge.dashHost, placeholder: "192.168.10.2")

            HStack(spacing: 10) {
                Button {
                    bridge.startAll()
                } label: {
                    Label("保存参数", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    bridge.startDiscovery()
                } label: {
                    Label("自动发现", systemImage: "antenna.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .font(.footnote)

            Text("「自动发现」靠车机的 UDP 8158 广播，发现后会填到上面的地址框。连不上时先在手机上确认已连车机热点，并点一次这里把「本地网络」权限授予掉。")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func fieldRow(title: String, text: Binding<String>, placeholder: String) -> some View {
        HStack {
            Text(title)
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(width: 72, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.footnote.monospaced())
                .padding(8)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - 统计

    private var statsCard: some View {
        let s = bridge.stats
        return VStack(alignment: .leading, spacing: 8) {
            Text("链路统计")
                .font(.footnote.weight(.semibold))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3),
                      spacing: 8) {
                statCell("抓帧", "\(s.frames)")
                statCell("编码", "\(s.encoded)")
                statCell("投车机", "\(s.pushed)")
                statCell("帧/秒", "\(s.fps)")
                statCell("码率", "\(s.kbps)k")
                statCell("限流丢帧", "\(s.dropped)")
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func statCell(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.footnote.monospaced().weight(.semibold))
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    // MARK: - 日志

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("日志")
                    .font(.footnote.weight(.semibold))
                Spacer()
                Button("清空") { bridge.clearLogs() }
                    .font(.caption)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(bridge.logs.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                }
                .frame(height: 180)
                .onChange(of: bridge.logs.count) { _ in
                    if let last = bridge.logs.indices.last {
                        withAnimation(.linear(duration: 0.1)) {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct RootView_Previews: PreviewProvider {
    static var previews: some View {
        RootView().environmentObject(BridgeController())
    }
}
