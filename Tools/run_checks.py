"""Run the unit or touch suite in a disposable copy with a separate simulator app."""
import argparse
from pathlib import Path
import base64
import io
import hashlib
import wave
import os
import re
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--ui", action="store_true", help="run XCUITest with generated fixtures (requires ffmpeg)")
parser.add_argument("--subtitles", action="store_true", help="benchmark local subtitle lookup and timing over ten runs")
parser.add_argument("--scroll", action="store_true", help="measure synchronous scroll work on a synthetic 10,000-row search list")
parser.add_argument("--destination", default="platform=iOS Simulator,name=iPhone 17e,OS=latest")
parser.add_argument("--only", action="append", help="repeat to select tests such as TouchTests/testVideoControls")
args = parser.parse_args()
if (args.scroll or args.subtitles) and (args.ui or args.only or (args.scroll and args.subtitles)):
    parser.error("Run each benchmark separately from --ui and --only")
destination = args.destination
if not destination.startswith("platform=iOS Simulator,"):
    raise SystemExit("Pass an iOS simulator destination")
os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")

with tempfile.TemporaryDirectory(prefix="whisper-tests-") as tmp:
    work = Path(tmp)
    project = Path("AsmrPlayer.xcodeproj")
    shutil.copytree(root / "AsmrPlayer", work / "AsmrPlayer")
    shutil.copyfile(root / "Build.xcconfig", work / "Build.xcconfig")
    schemes = project / "xcshareddata" / "xcschemes"
    shutil.copytree(root / schemes, work / schemes)
    bundle = "org.example.whispertouch" if args.ui else "org.example.whisperverify"
    text = (root / project / "project.pbxproj").read_text()
    text = re.sub(r"DEVELOPMENT_TEAM\s*=\s*[^;]*;", 'DEVELOPMENT_TEAM = "";', text)
    text = re.sub(r"PRODUCT_BUNDLE_IDENTIFIER\s*=\s*[^;]*;",
                  f'PRODUCT_BUNDLE_IDENTIFIER = "{bundle}.$(TARGET_NAME:rfc1034identifier)";', text)
    if not args.ui:
        shutil.copytree(root / "WhisperTests", work / "WhisperTests")
        if args.subtitles:
            args.only = ["RegressionTests/testSubtitleBenchmarks"]
            with (work / "WhisperTests/RegressionTests.swift").open("a") as tests:
                tests.write("\n" + (root / "Tools/SubtitleBenchmarks.swift").read_text())
        if args.scroll:
            args.only = ["RegressionTests/testTenThousandSearchScroll"]
            model = work / "AsmrPlayer/ViewModels/LibraryViewModel.swift"
            with model.open("a") as source:
                source.write("""
extension LibraryViewModel {
    func installScrollFixture(_ index: LibrarySnapshot) {
        syncTask?.cancel()
        searchIndexTask?.cancel()
        worksTask?.cancel()
        isIndexing = false
        snapshot = index
    }
}
""")
            with (work / "WhisperTests/RegressionTests.swift").open("a") as tests:
                tests.write("\n" + (root / "Tools/SearchScrollTests.swift").read_text())
    else:
        # Reuse the unit target as a UI runner only in this disposable copy.
        text = re.sub(r'BUNDLE_LOADER = [^;]+;', '', text)
        text = re.sub(r'TEST_HOST = [^;]+;', 'TEST_TARGET_NAME = Whisper;', text)
        text = text.replace("bundle.unit-test", "bundle.ui-testing")
        shutil.copytree(root / "WhisperTests/Fixtures", work / "WhisperTests/Fixtures")
        shutil.copyfile(root / "Tools/TouchTests.swift", work / "WhisperTests/WhisperTests.swift")
        (work / "WhisperTests/RegressionTests.swift").touch()
        video = work / "Sample.mp4"
        subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i",
                        "color=c=0x30435f:s=320x180:r=2:d=120", "-c:v", "libx264", "-pix_fmt", "yuv420p", video], check=True)
        payload = base64.b64encode(video.read_bytes()).decode()
        buffer = io.BytesIO()
        with wave.open(buffer, "wb") as audio:
            audio.setparams((1, 1, 8000, 480000, "NONE", ""))
            audio.writeframes(bytes([128]) * 480000)
        header = base64.b64encode(buffer.getvalue()[:44]).decode()
        app = work / "AsmrPlayer/AsmrPlayerApp.swift"
        fixture = r'''
        precondition(Bundle.main.bundleIdentifier == "org.example.whispertouch.Whisper")
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: AppStorageLocation.applicationSupportDirectory.appendingPathComponent("playback-progress.plist"))
        try? FileManager.default.removeItem(at: AppStorageLocation.applicationSupportDirectory.appendingPathComponent("voice-library-v1.plist"))
        for file in ["subtitle-tracks-v2.plist", "subtitle-matches.plist"] {
            try? FileManager.default.removeItem(at: AppStorageLocation.applicationSupportDirectory.appendingPathComponent(file))
        }
        for key in ["audio.primarySize","audio.secondarySize","audio.reading","audio.privateDisplay","audio.noHistory","audio.libraryLock","audio.fadeSeconds"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        for fixture in ["RJ990001 Night", "RJ990002 Rain", "Readme.txt", "Silence.zh.srt",
                        "Sample.en.srt", "Translation.zh.srt", "Dialogue.ja.vtt"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(fixture))
        }
        let silence = Data(base64Encoded: "WAV_HEADER")! + Data(repeating: 128, count: 480000)
        try! silence.write(to: dir.appendingPathComponent("Silence.wav"))
        if CommandLine.arguments.contains("--legacy-chinese") {
            let script = Data("1\n00:00:00,000 --> 00:00:24,000\n".utf8)
                + Data([0xbe, 0xc3, 0xb5, 0xc8, 0xc1, 0xcb])
                + Data("\n\n2\n00:00:24,000 --> 00:00:45,000\n".utf8)
                + Data([0xc7, 0xeb, 0xc4, 0xfa, 0xbd, 0xf8, 0xc8, 0xeb])
            try! script.write(to: dir.appendingPathComponent("Silence.zh.srt"))
        }
        try! silence.write(to: dir.appendingPathComponent("ToDelete.wav"))
        if CommandLine.arguments.contains("--saved-sleep") {
            let store = ListeningStore(directory: AppStorageLocation.applicationSupportDirectory, root: dir)
            let midnight = Calendar.current.startOfDay(for: Date())
            try! store.edit { notes in
                let first = notes.reference(to: dir.appendingPathComponent("Silence.wav"))
                let next = notes.reference(to: dir.appendingPathComponent("ToDelete.wav"))
                notes.sleep = [
                    .init(kind: .start, media: first, position: 10, date: midnight.addingTimeInterval(-55),
                          title: "雨夜 · 01 窗边", edition: "WAV"),
                    .init(kind: .action, media: first, position: 45, date: midnight.addingTimeInterval(-20),
                          title: "雨夜 · 01 窗边", edition: "WAV"),
                    .init(kind: .stop, media: next, position: 12, date: midnight.addingTimeInterval(7),
                          title: "雨夜 · 02 晚安", edition: "WAV")
                ]
            }
        }
        try! Data(base64Encoded: "PAYLOAD")!.write(to: dir.appendingPathComponent("Sample.mp4"))
        let manualVideo = CommandLine.arguments.contains("--manual-video")
        UserDefaults.standard.set(!manualVideo, forKey: "settings.subtitlesEnabled")
        if manualVideo {
            try! "1\n00:00:00,000 --> 00:00:45,000\n晚安\n".write(to: dir.appendingPathComponent("Translation.zh.srt"), atomically: true, encoding: .utf8)
            try! "WEBVTT\n\n00:00:00.000 --> 00:01:59.000\nおやすみ\n".write(to: dir.appendingPathComponent("Dialogue.ja.vtt"), atomically: true, encoding: .utf8)
        } else {
            try! "1\n00:00:00,000 --> 00:01:59,000\nCaption\n".write(to: dir.appendingPathComponent("Sample.en.srt"), atomically: true, encoding: .utf8)
        }
        UserDefaults.standard.set(false, forKey: "works.start")
        UserDefaults.standard.removeObject(forKey: "settings.searchFilters")
        if CommandLine.arguments.contains("--works") {
            for name in ["RJ990001 Night", "RJ990002 Rain"] {
                let root = dir.appendingPathComponent(name)
                try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                for (index, color) in [UIColor.systemTeal, .systemOrange].enumerated() {
                    let png = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).pngData { ctx in
                        color.setFill()
                        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
                    }
                    try! png.write(to: root.appendingPathComponent("art-\(index).png"))
                }
                for edition in ["SEあり", "SEなし"] {
                    let folder = dir.appendingPathComponent(name + "/" + edition + "/WAV")
                    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try! silence.write(to: folder.appendingPathComponent("03 Night.wav"))
                    if CommandLine.arguments.contains("--bilingual") {
                        try! "1\n00:00:00,000 --> 00:00:15,000\n静かな夜\n\n2\n00:00:15,000 --> 00:00:22,000\n星空\n".write(to: folder.appendingPathComponent("03 Night.ja.srt"), atomically: true, encoding: .utf8)
                    }
                    try! "1\n00:00:00,000 --> 00:00:22,000\nQuiet night\n\n2\n00:00:25,000 --> 00:00:30,000\nRain\n".write(to: folder.appendingPathComponent("03 Night.en.srt"), atomically: true, encoding: .utf8)
                }
            }
            try! "Notes".write(to: dir.appendingPathComponent("Readme.txt"), atomically: true, encoding: .utf8)
            UserDefaults.standard.set(SearchFilter.allCases.map(\.rawValue), forKey: "settings.searchFilters")
        }
        let language = CommandLine.arguments.contains("--zh") ? "simplifiedChinese" :
            (CommandLine.arguments.contains("--ja") ? "japanese" : "english")
        UserDefaults.standard.set(language, forKey: "settings.appLanguage")
        UserDefaults.standard.set(CommandLine.arguments.contains("--autoHide"), forKey: "settings.autoHideVideoControls")
    '''
        app.write_text(app.read_text().replace("    init() {", "    init() {" + fixture.replace("PAYLOAD", payload).replace("WAV_HEADER", header), 1))
    (work / project / "project.pbxproj").write_text(text)
    derived = "TouchVerification" if args.ui else "UnitVerification"
    # Concurrent device runs cannot share Xcode's build database.
    if args.ui and destination != parser.get_default("destination"):
        derived += "-" + hashlib.sha256(destination.encode()).hexdigest()[:8]
    only = ["-only-testing:WhisperTests/" + name for name in (args.only or [])]
    subprocess.run(["xcodebuild", "-project", str(project), "-scheme", "Whisper", "-destination", destination,
                    "-derivedDataPath", str(root / "build" / derived), "-parallel-testing-enabled", "NO",
                    "-collect-test-diagnostics", "never", *only, "test"], cwd=work, check=True)
