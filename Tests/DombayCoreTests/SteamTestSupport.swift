import Foundation
@testable import DombayCore

struct StopHere: Error {}

/// Windows Steam in a temporary folder: a fake Wine that acts like a small Windows, a fake `steam.exe`
/// and game, our helper file, an injected downloader. The state of each bottle's fake Wine is in
/// `fake/<bottle name>/`: `calls` (one line per call), `procs/<pid>` (one file per running fake
/// program, holding its image name) and flag files that change what the fakes do. Every fake program
/// ends by itself after at most 60 seconds, and all are killed when this object goes away.
final class SteamEnv: @unchecked Sendable {
    let box: WineSandbox
    let fm = FileManager.default
    var base: URL { box.root.appendingPathComponent("fake", isDirectory: true) }
    var helperURL: URL { box.root.appendingPathComponent("helper.exe") }
    let helperData = Data("MZ-dombay-helper".utf8) + SteamWebHelperFix.marker + Data(repeating: 0x41, count: 100)
    let original = SteamEnv.program(size: 4000, fill: 0x4F)    // "Steam's" steamwebhelper.exe
    let newOriginal = SteamEnv.program(size: 5000, fill: 0x4E) // what a Steam update brings

    /// A small but complete Windows program: `MZ`, a PE header with one section, and `fill` as its data.
    /// It is `size` bytes long; cut it short and it is no longer complete.
    static func program(size: Int, fill: UInt8) -> Data {
        var d = [UInt8](repeating: fill, count: size)
        for i in 0..<0x80 { d[i] = 0 }
        d[0] = 0x4D; d[1] = 0x5A
        d[0x3C] = 0x40                                   // the PE header is at 0x40
        d[0x40] = 0x50; d[0x41] = 0x45                   // "PE\0\0"
        d[0x46] = 1                                      // one section
        let table = 0x40 + 24                            // no optional header
        let raw = size - 0x80
        for i in 0..<4 { d[table + 16 + i] = UInt8((raw >> (8 * i)) & 0xFF) }   // SizeOfRawData
        d[table + 20] = 0x80                             // PointerToRawData
        return Data(d)
    }
    private var children: [Process] = []
    private let trashed = Trashed()

    final class Trashed: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var failing = false
        func add(_ n: String) { lock.withLock { items.append(n) } }
        var all: [String] { lock.withLock { items } }
    }

    var trashedNames: [String] { trashed.all }
    func makeTrashFail() { trashed.failing = true }
    func makeTrashWork() { trashed.failing = false }

    init() throws {
        box = try WineSandbox()
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try helperData.write(to: helperURL)
        try box.fakeWine(Self.wine(base.path), server: Self.server(base.path))
        try scripts("Steam")
    }

    private func scripts(_ bottle: String) throws {
        try fm.createDirectory(at: state(bottle).appendingPathComponent("procs"), withIntermediateDirectories: true)
        try Self.steamScript.write(to: state(bottle).appendingPathComponent("steam.sh"), atomically: true, encoding: .utf8)
        try Self.gameScript.write(to: state(bottle).appendingPathComponent("game.sh"), atomically: true, encoding: .utf8)
        try original.write(to: state(bottle).appendingPathComponent("original.exe"))   // what Steam "downloads"
    }

    deinit {
        killAll()
        for process in children where process.isRunning { process.terminate() }
        // Let the bottles be deleted even if a test left `dosdevices` read-only.
        for name in (try? fm.contentsOfDirectory(atPath: box.root.appendingPathComponent("Bottles").path)) ?? [] {
            chmod(box.root.appendingPathComponent("Bottles/\(name)/dosdevices").path, 0o700)
        }
    }

    func killAll() {
        for dir in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
            let procs = base.appendingPathComponent("\(dir)/procs")
            for pid in (try? fm.contentsOfDirectory(atPath: procs.path)) ?? [] {
                if let n = Int32(pid) { kill(n, SIGKILL) }
                try? fm.removeItem(at: procs.appendingPathComponent(pid))   // a killed fake cannot do it itself
            }
        }
    }

    // MARK: Pieces

    func state(_ bottle: String = "Steam") -> URL { base.appendingPathComponent(bottle, isDirectory: true) }
    func flag(_ name: String, _ bottle: String = "Steam") throws {
        try fm.createDirectory(at: state(bottle), withIntermediateDirectories: true)
        fm.createFile(atPath: state(bottle).appendingPathComponent(name).path, contents: Data())
    }
    func flagURL(_ name: String, _ bottle: String = "Steam") throws -> URL {
        try fm.createDirectory(at: state(bottle), withIntermediateDirectories: true)
        return state(bottle).appendingPathComponent(name)
    }
    func unflag(_ name: String, _ bottle: String = "Steam") {
        try? fm.removeItem(at: state(bottle).appendingPathComponent(name))
    }
    func has(_ name: String, _ bottle: String = "Steam") -> Bool { box.exists(state(bottle).appendingPathComponent(name)) }

    /// The fake programs now running in the bottle (image names).
    func running(_ bottle: String = "Steam") -> [String] {
        let procs = state(bottle).appendingPathComponent("procs")
        return ((try? fm.contentsOfDirectory(atPath: procs.path)) ?? []).map {
            box.text(procs.appendingPathComponent($0)).trimmingCharacters(in: .whitespacesAndNewlines)
        }.sorted()
    }

    /// Calls as `[argument, ...]`, without `tasklist`, in order.
    func calls(_ bottle: String = "Steam", includingTasklist: Bool = false) -> [[String]] {
        box.text(state(bottle).appendingPathComponent("calls")).split(separator: "\n").map {
            $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init).dropFirst().map { $0 }
        }.filter { includingTasklist || $0.first != "tasklist" }
    }

    func started(_ args: [String], _ bottle: String = "Steam") -> Int {
        calls(bottle).filter { $0 == args }.count
    }

    let steamExe = "C:\\Program Files (x86)\\Steam\\steam.exe"

    var timings: SteamTimings {
        var t = SteamTimings()
        t.pollInterval = .milliseconds(50)
        t.quietPeriod = .milliseconds(600)
        t.noProgressLimit = .seconds(30)
        t.setupCloseWait = .seconds(20)
        t.closeGrace = .milliseconds(1500)
        t.stopWait = .seconds(15)
        t.busyProbe = .seconds(4)
        t.fixCheckInterval = .milliseconds(200)
        t.fixCheckEarlyInterval = .milliseconds(200)
        t.startVisibleWait = .seconds(10)
        t.restartGap = .milliseconds(700)
        t.quickEnd = .milliseconds(800)
        t.commandTimeout = .seconds(30)
        t.shutdownRepeat = .seconds(2)
        return t
    }

    var bottles: BottleManager {
        let trashed = self.trashed
        return BottleManager(bottlesFolder: box.root.appendingPathComponent("Bottles")) { url in
            if trashed.failing { throw CocoaError(.fileWriteNoPermission) }
            trashed.add(url.lastPathComponent)
            try FileManager.default.removeItem(at: url)
        }
    }

    func store(arguments: [String] = [], timings: SteamTimings? = nil,
               downloader: SteamDownloader? = nil,
               known: [SteamKnownHelper] = [],
               hook: (@Sendable (SteamFixStep) throws -> Void)? = nil) -> SteamStore {
        SteamStore(runner: box.runner(inUseCheck: .seconds(30)), bottles: bottles, helper: helperURL,
                   downloader: downloader ?? Self.goodDownload, installerArguments: arguments,
                   timings: timings ?? self.timings, userName: "tester", knownHelpers: known, fixStepHook: hook)
    }

    static let goodDownload: SteamDownloader = { _ in
        SteamDownload(statusCode: 200, finalURL: SteamInstaller.url,
                      data: Data("MZ".utf8) + Data(repeating: 1, count: 1_200_000))
    }

    // MARK: Bottles on disk

    func bottle(_ name: String = "Steam") throws -> Bottle { try box.bottle(name, prepared: true) }

    func webHelperFolder(_ bottle: Bottle) -> URL {
        URL(fileURLWithPath: SteamPaths.path(bottle, SteamPaths.webHelperFolder), isDirectory: true)
    }

    /// A bottle with Steam installed. `webhelper`: nil for no file yet, else its bytes.
    func installedSteam(webhelper: Data? = nil, real: Data? = nil) throws -> Bottle {
        let b = try bottle()
        let steam = URL(fileURLWithPath: SteamPaths.path(b, SteamPaths.steamFolder), isDirectory: true)
        try box.dir(steam)
        try Data("steam".utf8).write(to: steam.appendingPathComponent("steam.exe"))
        if webhelper != nil || real != nil {
            try box.dir(webHelperFolder(b))
            if let webhelper { try webhelper.write(to: webHelperFolder(b).appendingPathComponent("steamwebhelper.exe")) }
            if let real { try real.write(to: webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe")) }
        }
        return b
    }

    /// A bottle with Steam installed and the fix in place.
    func readySteam() throws -> Bottle { try installedSteam(webhelper: padded(4000), real: original) }

    /// Lets a running fake Steam end, as if the user closed it. Waits until it has started, because it
    /// forgets an earlier request when it starts.
    func endSteam() async {
        _ = await box.wait { running().contains("steam.exe") }
        try? flag("shutdown")
    }

    func padded(_ size: Int) -> Data { helperData + Data(repeating: 0, count: size - helperData.count) }

    func read(_ b: Bottle, _ name: String) -> Data? {
        try? Data(contentsOf: webHelperFolder(b).appendingPathComponent(name))
    }

    /// Starts a fake program (`steam.sh` or `game.sh`) in the bottle on its own, as if it were left
    /// by an earlier Dombay. Returns when it has registered itself.
    func startFake(_ script: String, in b: Bottle, name: String? = nil) async throws {
        try scripts(b.name)
        let before = running(b.name).count
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [state(b.name).appendingPathComponent(script).path]
        process.environment = ["PATH": "/usr/bin:/bin", "WINEPREFIX": b.url.path, "FAKE_NAME": name ?? "game.exe"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        children.append(process)
        _ = await box.wait { running(b.name).count > before }
    }

    // MARK: The fake programs

    static func wine(_ base: String) -> String {
        """
        B='\(base)'
        P=$(basename "$WINEPREFIX")
        S="$B/$P"
        mkdir -p "$S/procs"
        { printf '%s' "$P"; for a in "$@"; do printf '|%s' "$a"; done; printf '\\n'; } >> "$S/calls"
        case "$1" in
          wineboot)
            if [ -f "$S/wineboot-hangs" ]; then
              while [ $SECONDS -lt 60 ]; do sleep 0.05; done
            fi
            exit 0 ;;
          reg) exit 0 ;;
          tasklist)
            if [ -f "$S/tasklist-slow" ]; then n=$(cat "$S/tasklist-slow"); sleep "${n:-1.5}"; touch "$S/tasklist-done"; fi
            fake=0
            if [ -f "$S/tasklist-fake-steam" ]; then
              c=$(cat "$S/tl-count" 2>/dev/null); c=$(( ${c:-0} + 1 )); echo $c > "$S/tl-count"
              if [ "$c" -ge "$(cat "$S/tasklist-fake-steam")" ]; then fake=1; fi
            fi
            if [ -f "$S/tasklist-fails" ]; then echo "tasklist: failed"; exit 1; fi
            echo "0024:fixme:tasklist:main stub" >&2
            if [ -f "$S/tasklist-garbage" ]; then printf 'Image Name\r\n'; exit 0; fi
            for n in start.exe services.exe winedevice.exe plugplay.exe svchost.exe explorer.exe rpcss.exe; do
              printf '"%s","32","Console","1","0 K"\r\n' "$n"
            done
            for f in "$S"/procs/*; do
              [ -e "$f" ] || continue
              read -r n < "$f"
              printf '"%s","%s","Console","1","0 K"\r\n' "$n" "$(basename "$f")"
            done
            if [ $fake = 1 ]; then printf '"steam.exe","7","Console","1","0 K"\r\n'; fi
            printf '"tasklist.exe","99","Console","1","0 K"\r\n'
            exit 0 ;;
          *SteamSetup.exe)
            [ -f "$WINEPREFIX/drive_c/SteamSetup.exe" ] && touch "$S/installer-copy-was-there"
            if [ -f "$S/installer-hangs" ]; then
              while [ ! -f "$S/installer-release" ] && [ $SECONDS -lt 60 ]; do sleep 0.05; done
            fi
            if [ -f "$S/installer-cancel" ]; then exit 1; fi
            d="$WINEPREFIX/drive_c/Program Files (x86)/Steam"
            if [ -f "$S/installer-other-folder" ]; then d="$WINEPREFIX/drive_c/Games/Steam"; fi
            mkdir -p "$d"
            echo steam > "$d/steam.exe"
            if [ -f "$S/installer-makes-games" ]; then
              mkdir -p "$d/steamapps"; echo game > "$d/steamapps/appmanifest_250900.acf"
            fi
            if [ -f "$S/installer-starts-steam" ]; then sh "$S/steam.sh" </dev/null >/dev/null 2>&1 & fi
            exit 0 ;;
          *steam.exe)
            if [ "$2" = "-shutdown" ]; then
              for f in "$S"/procs/*; do
                [ -e "$f" ] || continue
                read -r n < "$f"
                if [ "$n" = steam.exe ]; then touch "$S/shutdown"; fi
              done
              exit 0
            fi
            if [ -f "$S/slow-start" ]; then rm -f "$S/slow-start"; sleep 4; fi
            for f in "$S"/procs/*; do
              [ -e "$f" ] || continue
              read -r n < "$f"
              if [ "$n" = steam.exe ]; then touch "$S/front"; exit 0; fi
            done
            if [ -f "$S/stuck-launcher" ]; then sh "$S/steam.sh"; echo $$ > "$S/stuck-pid"; exec sleep 45; fi
            exec sh "$S/steam.sh" ;;
        esac
        exit 0
        """
    }

    static func server(_ base: String) -> String {
        """
        B='\(base)'
        P=$(basename "$WINEPREFIX")
        S="$B/$P"
        mkdir -p "$S/procs"
        case "$1" in
          -w)
            if [ -f "$S/w-fails" ]; then
              n=$(cat "$S/w-fails")
              if [ "$n" -gt 0 ]; then echo $((n-1)) > "$S/w-fails"; exit 5; fi
            fi
            while [ $SECONDS -lt 60 ] && [ -n "$(ls "$S/procs" 2>/dev/null)" ]; do sleep 0.05; done
            exit 0 ;;
          -k)
            live=""
            for f in "$S"/procs/*; do [ -e "$f" ] || continue; read -r n < "$f"; live="$live $n"; done
            printf '%s|SERVER|-k|%s\\n' "$P" "$live" >> "$S/calls"
            any=1
            for f in "$S"/procs/*; do
              [ -e "$f" ] || continue
              any=0
              kill -9 "$(basename "$f")" 2>/dev/null
              rm -f "$f"
            done
            if [ -f "$S/k-link-check" ]; then
              ln -s / "$WINEPREFIX/dosdevices/d:"; sleep 1
              if [ -L "$WINEPREFIX/dosdevices/d:" ]; then touch "$S/link-survived"; fi
            fi
            if [ -f "$S/k-starts-steam" ]; then
              rm -f "$S/k-starts-steam"
              ( sh "$S/steam.sh" ) </dev/null >/dev/null 2>&1 &
            fi
            exit $any ;;
        esac
        exit 0
        """
    }

    /// The fake `steam.exe`. It is the only thing that behaves differently by flag files.
    static let steamScript = """
    S=$(dirname "$0")
    rm -f "$S/shutdown"   # before it is listed, so that no request to the listed one is lost
    echo steam.exe > "$S/procs/$$"
    trap 'rm -f "$S/procs/$$"; exit 0' TERM INT HUP
    d="$WINEPREFIX/drive_c/Program Files (x86)/Steam"
    w="$d/bin/cef/cef.win64"
    if [ -f "$S/steam-exits-now" ]; then rm -f "$S/procs/$$"; exit 0; fi
    if [ -f "$S/steam-fails" ]; then rm -f "$S/procs/$$"; exit 3; fi
    # Hangs like a Steam that crashed under Rosetta: nothing changes. The file `stuck` holds how many
    # starts hang ("always" for all); the hang ends only when the bottle's programs are stopped.
    if [ -f "$S/stuck" ]; then
      n=$(cat "$S/stuck")
      if [ "$n" = always ] || [ "${n:-0}" -gt 0 ]; then
        [ "$n" = always ] || echo $((n-1)) > "$S/stuck"
        while [ $SECONDS -lt 60 ]; do sleep 0.05; done
        rm -f "$S/procs/$$"; exit 0
      fi
    fi
    if [ -f "$S/links-drive" ]; then
      if ln -s / "$WINEPREFIX/dosdevices/d:" 2>/dev/null; then touch "$S/link-made"; fi
    fi
    if [ -f "$S/links-drive-watch" ]; then
      ln -s / "$WINEPREFIX/dosdevices/d:" 2>/dev/null
      sleep 1
      if [ -L "$WINEPREFIX/dosdevices/d:" ]; then touch "$S/link-survived"; fi
    fi
    if [ -f "$S/locks-drive" ]; then
      while :; do
        ln -s / "$WINEPREFIX/dosdevices/d:" 2>/dev/null
        chmod 500 "$WINEPREFIX/dosdevices"
        if [ -L "$WINEPREFIX/dosdevices/d:" ]; then break; fi
        chmod 700 "$WINEPREFIX/dosdevices"
      done
    fi
    # Real Steam after an unclean end (it never removed its marker): it checks checksums, not only sizes,
    # and puts its own file back over a helper that is not the original.
    dirty="$d/fake-dirty"
    if [ -f "$dirty" ] && [ -f "$w/steamwebhelper.exe" ] && ! cmp -s "$w/steamwebhelper.exe" "$S/original.exe"; then
      cp "$S/original.exe" "$w/steamwebhelper.exe"; touch "$S/replaced-helper"
    fi
    [ -d "$d" ] && touch "$dirty"
    if [ -f "$S/fake-download" ]; then
      mkdir -p "$d/logs"
      i=1
      while [ $i -le 12 ]; do
        echo "[2026-01-01 00:00:00] Downloading update ($i of 100 KB)..." >> "$d/logs/bootstrap_log.txt"
        i=$((i+1)); sleep 0.2
      done
    fi
    if [ ! -f "$w/steamwebhelper.exe" ] && [ -f "$S/downloads-webhelper" ]; then
      mkdir -p "$w"
      head -c 1000 "$S/original.exe" > "$w/steamwebhelper.exe"
      sleep 0.3
      cp "$S/original.exe" "$w/steamwebhelper.exe"
    fi
    if [ -f "$S/restart-overlap" ]; then
      rm -f "$S/restart-overlap" "$dirty"; sleep 0.3; touch "$S/restarted"
      sh "$S/steam.sh" </dev/null >/dev/null 2>&1 &
      sleep 0.2; rm -f "$S/procs/$$"; exit 0
    fi
    if [ -f "$S/restart-gap" ]; then
      rm -f "$S/restart-gap" "$dirty"; sleep 0.3; touch "$S/restarted"
      ( sleep 0.8; sh "$S/steam.sh" ) </dev/null >/dev/null 2>&1 &
      rm -f "$S/procs/$$"; exit 0
    fi
    while [ $SECONDS -lt 60 ]; do
      if [ -f "$S/shutdown" ] && [ ! -f "$S/ignore-shutdown" ]; then break; fi
      sleep 0.05
    done
    if [ -f "$S/shutdown-restarts-gap" ]; then
      rm -f "$S/shutdown-restarts-gap"; touch "$S/restarted"
      ( sleep 0.8; sh "$S/steam.sh" ) </dev/null >/dev/null 2>&1 &
    fi
    if [ -f "$S/shutdown-restarts-overlap" ]; then
      rm -f "$S/shutdown-restarts-overlap"
      sh "$S/steam.sh" </dev/null >/dev/null 2>&1 &
      n=0
      while [ $n -lt 100 ] && [ "$(grep -l steam.exe "$S"/procs/* | wc -l)" -lt 2 ]; do sleep 0.05; n=$((n+1)); done
      touch "$S/restarted"
    fi
    rm -f "$S/procs/$$" "$dirty"   # a clean end; a kill or a crash leaves it
    exit 0
    """

    /// A game: runs until it is killed.
    static let gameScript = """
    S=$(dirname "$0")
    echo "${FAKE_NAME:-game.exe}" > "$S/procs/$$"
    trap 'rm -f "$S/procs/$$"; exit 0' TERM INT HUP
    while [ $SECONDS -lt 60 ]; do sleep 0.05; done
    rm -f "$S/procs/$$"
    """
}
