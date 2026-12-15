import SwiftUI

struct LastNight: View {
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var library: LibraryViewModel

    var body: some View {
        if !settings.noHistory, let rows = library.notes.sleep, !rows.isEmpty {
            Section("睡前续听") {
                ForEach(rows) { point in
                    Button { player.resumeSleepPosition(point) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: point.kind == .start ? "timer" : point.kind == .action ? "hand.tap" : "moon")
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(L10n.string(point.kind == .start ? "开始定时" : point.kind == .action ? "最后一次操作" : "实际停止"))
                                if !settings.privateDisplay {
                                    Text([point.title, point.edition].compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).lineLimit(2).foregroundStyle(.secondary)
                                }
                                Text(point.date, style: .date).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(MediaMetadataFormatter.time(point.position)).monospacedDigit()
                        }
                    }.foregroundStyle(.primary)
                }
            }
        }
    }
}

struct BedtimeView: View {
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var library: LibraryViewModel
    @Environment(\.dismiss) var dismiss
    @State private var minutes = 30
    @State private var dark = false

    var body: some View {
        NavigationStack {
            Group {
                if dark {
                    quiet
                } else {
                    Form {
                        if player.state.sleepTimer.isActive {
                            Section {
                                status
                                if player.state.isSleepTimerRunning {
                                    Button("暂停睡眠定时") { player.pauseSleepTimer() }
                                } else if player.state.isSleepTimerPaused {
                                    Button("继续睡眠定时") { player.resumeSleepTimer() }
                                }
                                if player.state.remainingSleepTime != nil { extendButton }
                                Button("取消定时", role: .destructive) { player.stopSleep() }
                            }
                        }
                        Section {
                            Stepper(L10n.minuteCount(minutes), value: $minutes, in: 5...180, step: 5)
                            Button("开始定时") {
                                player.setSleepTimer(duration: Double(minutes) * 60)
                            }.accessibilityIdentifier("sleep.start")
                            Button("本轨结束暂停") { player.stopAt(.track) }
                            if let file = player.state.sourceURL, library.workTrack(for: file)?.1 != nil {
                                Button("正篇结束暂停") { player.stopAt(.work) }
                            }
                        } header: { Text("停止条件") }
                          footer: { Text("按轨或按作品停止会暂停循环。正篇结束后不播放特典。") }
                        Section {
                            Picker("音量渐弱", selection: $settings.fadeSeconds) {
                                Text("关闭").tag(0.0)
                                ForEach([30,60,120], id: \.self) { value in
                                    Text("\(value) s").tag(Double(value))
                                }
                            }.pickerStyle(.segmented)
                        } header: { Text("音量渐弱") }
                        Section {
                            Button("进入暗屏") { dark = true }
                                .accessibilityIdentifier("sleep.dark")
                        }
                    }
                }
            }
            .navigationTitle(dark ? "" : L10n.string("睡眠定时"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭").accessibilityIdentifier("sleep.close")
                }
                if dark {
                    ToolbarItem(placement: .topBarTrailing) { Button("定时设置") { dark = false } }
                }
            }
        }.preferredColorScheme(dark ? .dark : nil)
    }

    private var status: some View {
        Text(player.state.sleepTimer.status).monospacedDigit()
    }

    private var extendButton: some View {
        Button("再听 5 分钟") { player.extendSleep() }.accessibilityIdentifier("sleep.extend")
    }

    private var quiet: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 4)
            status.font(.largeTitle.weight(.light))
            Button { player.togglePlay() } label: {
                Image(systemName: player.state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.largeTitle).frame(width: 94, height: 94)
                    .background(.white.opacity(0.1), in: Circle())
            }.accessibilityLabel(player.state.playPauseLabel)
            Spacer(minLength: 4)
            if player.state.remainingSleepTime != nil {
                extendButton
                    .frame(maxWidth: .infinity, minHeight: 50).background(.white.opacity(0.09), in: Capsule())
            }
            if player.state.sleepTimer.isActive {
                Button("取消定时") { player.stopSleep() }.frame(minHeight: 44)
            }
        }.padding(.horizontal, 28).padding(.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(Color(white: 0.65)).background(Color.black.ignoresSafeArea())
    }
}
