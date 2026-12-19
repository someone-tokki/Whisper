import SwiftUI

struct BedtimeResumeButton: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var library: LibraryViewModel
    @State private var presented = false

    var body: some View {
        if !settings.noHistory, library.notes.sleep?.isEmpty == false {
            Button { presented = true } label: {
                Label("睡前续听", systemImage: "moon.zzz")
            }
            .accessibilityIdentifier("sleep.history")
            .sheet(isPresented: $presented) {
                BedtimePositions()
            }
        }
    }
}

private struct BedtimePositions: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var library: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let points = settings.noHistory ? [] : library.notes.sleepChoices
        NavigationStack {
            List {
                Section {
                    ForEach(points) { point in
                        Button {
                            dismiss()
                            player.resumeSleepPosition(point)
                        } label: {
                            row(point)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sleep.resume.\(point.kind.rawValue)")
                    }
                } footer: {
                    if zip(points, points.dropFirst()).contains(where: { $0.position > $1.position }) {
                        Text("换轨、循环或回听后，轨内位置可能变小。")
                    }
                }
            }
            .navigationTitle("睡前续听")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [points.count == 3 ? .fraction(0.7) : .medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ point: SleepPosition) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.string(point.kind == .start ? "开始定时" : point.kind == .action ? "最后一次操作" : "实际停止"))
                    .font(.headline)
                Text(point.date, format: .dateTime.month().day().hour().minute().second())
                    .font(.subheadline.monospacedDigit())
                if !settings.privateDisplay {
                    Text([point.title, point.edition].compactMap { $0 }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 4) {
                Text("轨内位置").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    Image(systemName: "play.fill").font(.caption2).accessibilityHidden(true)
                    Text(MediaMetadataFormatter.time(point.position)).font(.headline.monospacedDigit())
                }.foregroundStyle(.tint)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

struct BedtimeView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var library: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var minutes = 30.0
    @State private var editingDuration = false
    @State private var dark = false

    private var timer: SleepTimer { player.state.sleepTimer }

    var body: some View {
        NavigationStack {
            Group {
                if dark {
                    quiet
                } else {
                    Form {
                        Section {
                            VStack(spacing: 16) {
                                if timer.boundary == nil {
                                    SleepDial(selected: minutes * 60)
                                } else {
                                    Label(timer.status, systemImage: "moon.fill").font(.headline)
                                }
                                if timer.isActive {
                                    if timer.duration != nil { timerActions }
                                    Button("取消定时", role: .destructive) { player.stopSleep() }
                                        .frame(minHeight: 44)
                                        .buttonStyle(.plain).foregroundStyle(.red)
                                        .accessibilityIdentifier("sleep.cancel")
                                } else {
                                    durationEditor
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                        }
                        Section {
                            if timer.isActive {
                                DisclosureGroup(isExpanded: $editingDuration) {
                                    durationEditor.padding(.vertical, 8)
                                } label: {
                                    Label(timer.duration == nil ? "倒计时" : "调整时长", systemImage: "timer")
                                }
                            }
                            boundaryButton(.track)
                            if let file = player.state.sourceURL, library.workTrack(for: file)?.1 != nil {
                                boundaryButton(.work)
                            }
                        } header: { Text("停止条件") }
                          footer: { Text("按轨或按作品停止会暂停循环。正篇结束后不播放特典。") }
                        Section {
                            Picker("音量渐弱", selection: $settings.fadeSeconds) {
                                Text("关闭").tag(0.0)
                                ForEach([30, 60, 120], id: \.self) { value in
                                    Text("\(value) s").tag(Double(value))
                                }
                            }.pickerStyle(.segmented)
                        } header: { Text("音量渐弱") }
                    }
                }
            }
            .navigationTitle(dark ? "" : L10n.string("睡眠定时"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("完成").accessibilityIdentifier("sleep.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if dark {
                        Button("定时设置") { dark = false }
                    } else {
                        Button("进入暗屏") { dark = true }.accessibilityIdentifier("sleep.dark")
                    }
                }
            }
        }
        .preferredColorScheme(dark ? .dark : nil)
        .onChange(of: timer.duration, initial: true) { _, value in
            editingDuration = false
            if let value { minutes = min(180, max(5, (value / 300).rounded() * 5)) }
        }
    }

    private var durationEditor: some View {
        VStack(spacing: 12) {
            if timer.isActive {
                Text(L10n.minuteCount(Int(minutes))).font(.headline.monospacedDigit())
            }
            HStack(spacing: 8) {
                adjustButton(-5)
                Slider(value: $minutes, in: 5...180, step: 5)
                    .accessibilityLabel("定时时长")
                    .accessibilityValue(L10n.minuteCount(Int(minutes)))
                    .accessibilityIdentifier("sleep.duration")
                adjustButton(5)
            }
            Button {
                player.setSleepTimer(duration: minutes * 60)
                editingDuration = false
            } label: {
                Text(timer.duration == nil ? "开始定时" : "应用新时长")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("sleep.start")
        }
    }

    private func adjustButton(_ value: Double) -> some View {
        Button { minutes += value } label: {
            Image(systemName: value > 0 ? "plus" : "minus")
                .font(.headline).frame(width: 44, height: 44)
                .background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(value > 0 ? "增加 5 分钟" : "减少 5 分钟")
        .disabled(!(5...180).contains(minutes + value))
    }

    private var timerActions: some View {
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        let paused = player.state.isSleepTimerPaused
        return layout {
            Button {
                player.toggleSleepTimer(duration: minutes * 60)
            } label: {
                Label(paused ? "继续" : "暂停", systemImage: paused ? "play.fill" : "pause.fill")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel(paused ? "继续睡眠定时" : "暂停睡眠定时")
            .accessibilityIdentifier(paused ? "sleep.resume" : "sleep.pause")
            extendButton.buttonStyle(.bordered)
        }
    }

    private var extendButton: some View {
        Button { player.extendSleep() } label: {
            Text("再听 5 分钟").frame(maxWidth: .infinity, minHeight: dark ? 50 : 32)
        }
        .accessibilityIdentifier("sleep.extend")
    }

    private func boundaryButton(_ boundary: SleepBoundary) -> some View {
        let selected = timer.boundary == boundary
        return Button {
            if selected { player.stopSleep() }
            else { player.stopAt(boundary) }
        } label: {
            HStack {
                Label(boundary == .track ? "本轨结束暂停" : "正篇结束暂停",
                      systemImage: boundary == .track ? "music.note" : "music.note.list")
                    .foregroundStyle(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(boundary == .track ? "sleep.track" : "sleep.work")
    }

    private var quiet: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 22) {
                Spacer(minLength: 8)
                quietStatus
                quietControls
                Spacer(minLength: 8)
            }
            ScrollView {
                HStack(spacing: 24) {
                    quietStatus
                    quietControls
                }
                .padding(.vertical)
            }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Color(white: 0.65))
        .background(Color.black.ignoresSafeArea())
    }

    @ViewBuilder private var quietStatus: some View {
        if timer.duration != nil {
            SleepDial(selected: minutes * 60, dimmed: true)
        } else {
            Text(timer.status).font(.title.weight(.light)).multilineTextAlignment(.center)
        }
    }

    private var quietControls: some View {
        VStack(spacing: 14) {
            Button { player.togglePlay() } label: {
                Image(systemName: player.state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.largeTitle).frame(width: 94, height: 94)
                    .background(.white.opacity(0.1), in: Circle())
            }.accessibilityLabel(player.state.playPauseLabel)
            if timer.duration != nil {
                extendButton.background(.white.opacity(0.09), in: Capsule())
            }
            if timer.isActive {
                Button("取消定时") { player.stopSleep() }.frame(minHeight: 44)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct SleepDial: View {
    // The deadline stays constant while the player publishes countdown ticks.
    @EnvironmentObject private var player: PlayerViewModel
    let selected: TimeInterval
    var dimmed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let timer = player.state.sleepTimer
        let now = Date()
        let remaining = timer.remaining(at: now)
        let fraction = timer.remainingFraction(at: now) ?? 1
        let tint = dimmed ? Color(white: 0.4) : Color(red: 0.35, green: 0.68, blue: 1)
        let paused = player.state.isSleepTimerPaused
        let time = MediaMetadataFormatter.time(ceil(remaining ?? selected))
        ZStack {
            Circle().stroke(Color(.tertiarySystemFill), lineWidth: 8)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: fraction)
            VStack(spacing: 6) {
                Image(systemName: paused ? "pause.fill" : "moon.stars.fill")
                    .font(.title3).foregroundStyle(tint)
                Text(time)
                    .font(.system(size: 38, weight: .medium, design: .rounded))
                    .monospacedDigit().contentTransition(.numericText())
                Text(remaining == nil ? "定时时长" : paused ? "已暂停" : "剩余时间")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1).minimumScaleFactor(0.65)
            .padding(.horizontal, 16)
        }
        .frame(width: 182, height: 182)
        .padding(5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(remaining == nil ? L10n.string("定时时长") : L10n.string(paused ? "已暂停" : "剩余时间"))
        .accessibilityValue(time)
        .accessibilityIdentifier("sleep.dial")
    }
}
