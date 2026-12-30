import SwiftUI
import MiOSFlasherCore

struct SmartRangePanel: View {
    @EnvironmentObject private var model: AppModel
    @Binding var activeModal: ConfirmModalData?
    @State private var expanded = true
    @FocusState private var ahFocused: Bool

    private let presetAhValues = ["57", "72", "100", "120", "140"]

    private var busy: Bool {
        model.smartRangeBusy || model.themeBusy || model.flashing || model.wifiBusy
    }

    private var hostEmpty: Bool {
        model.tftIP.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var summaryPill: (text: String, color: Color) {
        if model.smartRangeSupported == false {
            return ("需升级固件", Palette.amber)
        }
        guard let s = model.smartRange else {
            return ("未查询", Palette.muted)
        }
        if s.isEnabled {
            let ah = String(format: "%.0fAh", Double(s.capacityDah) / 10.0)
            return ("已启用 \(ah)", Palette.green)
        }
        return ("未启用", Palette.muted)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "battery.100.bolt")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Palette.green)
                    Text("智能续航 v2")
                        .font(.subheadline.bold())
                        .foregroundColor(Palette.text)
                    Pill(text: summaryPill.text, color: summaryPill.color)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Palette.muted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Text("填写电池标称容量 (10.0 ~ 250.0 Ah) 保存后，内置 UI 与全部 .ntm 主题自动切换为智能续航；单次骑行平稳单调递减，跨骑行学习真实电耗与冬夏温降。")
                    .font(.system(size: 10.5))
                    .foregroundColor(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)

                if model.smartRangeSupported == false {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .padding(.top, 1)
                        Text(model.smartRangeNote)
                            .font(.system(size: 11, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundColor(Palette.amber)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.amber.opacity(0.12)))
                } else if let s = model.smartRange {
                    statusView(s)
                } else {
                    Text(model.smartRangeNote)
                        .font(.system(size: 11))
                        .foregroundColor(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    TextField("电池容量 Ah（如 57 或 120）", text: $model.smartRangeAhInput)
                        .focused($ahFocused)
                        .font(.system(size: 12, design: .monospaced))
                        .keyboardType(.decimalPad)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Palette.background))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.stroke, lineWidth: 1))
                        .foregroundColor(Palette.text)
                        .disabled(busy)
                        .toolbar {
                            ToolbarItemGroup(placement: .keyboard) {
                                Spacer()
                                Button("完成") { ahFocused = false }
                            }
                        }

                    Text("Ah")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(Palette.muted)

                    Button(model.smartRangeBusy ? "通信中" : "刷新") {
                        ahFocused = false
                        model.refreshSmartRange()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Palette.blue)
                    .disabled(busy || hostEmpty)
                }

                HStack(spacing: 6) {
                    ForEach(presetAhValues, id: \.self) { ah in
                        Button {
                            ahFocused = false
                            model.smartRangeAhInput = ah
                        } label: {
                            Text("\(ah)Ah")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundColor(model.smartRangeAhInput == ah ? .black : Palette.text.opacity(0.9))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(model.smartRangeAhInput == ah ? Palette.green : Palette.surface)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    ActionButton(title: "保存并启用", icon: "checkmark.circle", color: Palette.green, filled: true,
                                 disabled: busy || hostEmpty) {
                        ahFocused = false
                        handleSaveTapped()
                    }
                    ActionButton(title: "重置学习", icon: "arrow.counterclockwise", color: Palette.amber,
                                 disabled: busy || hostEmpty) {
                        ahFocused = false
                        handleResetTapped()
                    }
                    ActionButton(title: "恢复原厂", icon: "power", color: Palette.red,
                                 disabled: busy || hostEmpty) {
                        ahFocused = false
                        handleDisableTapped()
                    }
                }
            }
        }
        .font(.footnote)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.subCard))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.green.opacity(0.28), lineWidth: 1))
    }

    @ViewBuilder
    private func statusView(_ s: MthClient.SmartRangeStatus) -> some View {
        let sourceText: String = {
            if s.isProxyPv { return "功率÷实时总压 (P/V)" }
            if s.isLiveCurrOk { return "BMS 实测总电流 (0x3E)" }
            if s.isLiveVoltOk { return "DIS 实时总压在线 (待骑行锁定电流源)" }
            return "等待 DIS 实时电流/总压握手"
        }()

        let tempText: String = s.isTempValid
            ? "\(s.ambientTempC)°C (低温权重 \(s.coldWeightPct)%)"
            : "未同步蓝牙天气 (ALL 综合通道)"

        VStack(alignment: .leading, spacing: 5) {
            if !s.isEnabled {
                HStack(spacing: 6) {
                    Pill(text: "未启用", color: Palette.muted)
                    Text(String(format: "原厂续航 %.1f km", Double(s.stockRangeDkm) / 10.0))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(Palette.text)
                }
                KeyValueRow(key: "采样通道", value: sourceText)
                KeyValueRow(key: "环境温度", value: tempText)
            } else {
                let stateLabel = (s.state >= 2 ? "已收敛稳态" : "初始收敛中") + (s.isCharging ? " · 充电中" : "")
                let qEffMah = Double(s.qEff01mAh) * 0.1
                let consText: String = {
                    if s.liveVoltCv >= 2500 {
                        let volt = Double(s.liveVoltCv) * 0.01
                        let whKm = qEffMah * volt * 0.001
                        return String(format: "%.1f mAh/km (≈ %.1f Wh/km @ %.2fV)", qEffMah, whKm, volt)
                    }
                    return String(format: "%.1f mAh/km", qEffMah)
                }()

                HStack(spacing: 6) {
                    Pill(text: "已启用 · \(stateLabel)", color: Palette.green)
                    Spacer()
                    Text(String(format: "%.1f Ah", Double(s.capacityDah) / 10.0))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(Palette.green)
                }

                KeyValueRow(key: "温区净可用", value: String(format: "%.1f Ah (截止底线 %.2f%%)",
                                                           Double(s.cEffDah) / 10.0,
                                                           Double(s.reservePctX4) * 0.25))
                KeyValueRow(key: "智能 / 满电", value: String(format: "%.1f km / %.1f km",
                                                           Double(s.dispRangeDkm) / 10.0,
                                                           Double(s.fullRangeDkm) / 10.0))
                KeyValueRow(key: "目标 / 原厂", value: String(format: "%.1f km / %.1f km",
                                                           Double(s.targetRangeDkm) / 10.0,
                                                           Double(s.stockRangeDkm) / 10.0))
                KeyValueRow(key: "长期电耗", value: consText)
                KeyValueRow(key: "采样源", value: sourceText)
                KeyValueRow(key: "环境温度", value: tempText)
                KeyValueRow(key: "学习成熟度", value: String(format: "%.1f / 120.0 km · 累计 %u km (seq=%u)",
                                                           Double(s.learnedMaturityDkm) / 10.0,
                                                           s.lifetimeKm,
                                                           s.seq))
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 9).fill(Palette.background.opacity(0.75)))
    }

    private func handleSaveTapped() {
        guard let dah = model.parseSmartRangeInputDeciAh() else {
            model.notice = "请先输入电池标称容量（单位 Ah，如 57 或 120）"
            return
        }
        guard (MthClient.rangeCapMinDah...MthClient.rangeCapMaxDah).contains(dah) else {
            model.notice = "电池容量范围需在 10.0 ~ 250.0 Ah 之间"
            return
        }
        if let cur = model.smartRange, cur.isEnabled, cur.capacityDah != dah, cur.learnedMaturityDkm > 0 {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                activeModal = ConfirmModalData(
                    icon: "battery.100.bolt",
                    accentColor: Palette.amber,
                    title: "修改电池标称容量？",
                    message: String(format: "当前车机已按 %.1f Ah 累计学习 %.1f km。修改容量为 %.1f Ah 将自动重置旧学习记录并重新收敛。",
                                    Double(cur.capacityDah) / 10.0,
                                    Double(cur.learnedMaturityDkm) / 10.0,
                                    Double(dah) / 10.0),
                    confirmTitle: "确认修改"
                ) {
                    model.submitSmartRangeConfig(capacityDah: dah, resetLearning: false)
                }
            }
        } else {
            model.submitSmartRangeConfig(capacityDah: dah, resetLearning: false)
        }
    }

    private func handleResetTapped() {
        let targetDah: Int
        if let cur = model.smartRange, cur.capacityDah >= MthClient.rangeCapMinDah {
            targetDah = cur.capacityDah
        } else if let inputDah = model.parseSmartRangeInputDeciAh(),
                  (MthClient.rangeCapMinDah...MthClient.rangeCapMaxDah).contains(inputDah) {
            targetDah = inputDah
        } else {
            model.notice = "请先刷新状态或输入有效的电池容量 (10.0 ~ 250.0 Ah)"
            return
        }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            activeModal = ConfirmModalData(
                icon: "arrow.counterclockwise",
                accentColor: Palette.amber,
                title: "重置智能续航学习数据？",
                message: String(format: "确定重置 %.1f Ah 电池的长期电耗与冬夏温区学习记录吗？重置后将恢复初始先验电耗 (460.0 mAh/km) 重新学习。",
                                Double(targetDah) / 10.0),
                confirmTitle: "确认重置"
            ) {
                model.submitSmartRangeConfig(capacityDah: targetDah, resetLearning: true)
            }
        }
    }

    private func handleDisableTapped() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            activeModal = ConfirmModalData(
                icon: "power",
                accentColor: Palette.red,
                title: "恢复车机原厂续航？",
                message: "确定关闭智能续航并恢复车机原厂续航显示吗？",
                confirmTitle: "恢复原厂"
            ) {
                model.submitSmartRangeConfig(capacityDah: 0, resetLearning: false)
            }
        }
    }
}
