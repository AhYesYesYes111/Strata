import AppKit

@main
enum MixerDiscoveryTests {
    @MainActor
    static func main() async throws {
        try equalizerSnapshotAndEdits()
        let fm = FileManager.default
        // Keep the fixture's socket path within sockaddr_un.sun_path.
        let temp = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        let directory = temp.appendingPathComponent("ft-mixer")
        var changes: [Bool] = []
        guard let watcher = MixerSocketDirectory(path: directory.path, changed: { changes.append($0) }) else {
            fatalError("Could not watch fixture directory")
        }
        try await wait { !changes.isEmpty }
        changes.removeAll()
        let entry = directory.appendingPathComponent("v2-\(getpid())")
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        precondition(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_un()
        let bytes = Array(entry.path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        precondition(bound == 0)
        try await wait { changes.contains(false) }
        let identifiers = [NSRunningApplication.current.bundleIdentifier].compactMap { $0 }
        precondition(watcher.hasPendingPeer(identifiers: identifiers))
        try fm.removeItem(at: entry)
        precondition(!watcher.hasPendingPeer(identifiers: identifiers))
        try fm.moveItem(at: directory, to: temp.appendingPathComponent("old"))
        try await wait { changes.contains(true) }
        withExtendedLifetime(watcher) {}

        // When a path cannot host a bridge socket, discovery must be able to poll.
        try Data().write(to: directory)
        precondition(MixerSocketDirectory(path: directory.path) { _ in } == nil)
        print("PASS mixer discovery, directory replacement and polling fallback")
    }

    private static func equalizerSnapshotAndEdits() throws {
        let flat = Array(repeating: 0.0, count: 10)
        let bass = [6.0, 4, 2, 0, 0, 0, 0, 0, 0, 0]
        var app: [String: Any] = [
            "id": "music", "name": "Music", "volume": 0.5, "muted": false,
            "isMultiDevice": false, "eqEnabled": true
        ]
        var reply: [String: Any] = [
            "clientID": "client", "processID": 5, "inputs": [], "outputs": [], "apps": [app],
            "appAudioAuthorized": true, "outputPriorityEnabled": true
        ]
        func decodeReply() throws -> MixerSnapshot {
            try JSONDecoder().decode(MixerSnapshot.self, from: JSONSerialization.data(withJSONObject: reply))
        }

        let legacy = try decodeReply()
        precondition(legacy.apps[0].volume == 0.5 && legacy.apps[0].eqEnabled == true)
        precondition(legacy.apps[0].eqBandGains == nil && legacy.eqPresets == nil)

        app["eqBandGains"] = flat
        var otherApp = app
        otherApp["id"] = "browser"
        reply["apps"] = [app, otherApp]
        reply["eqPresets"] = [["id": "bass", "name": "Bass", "bandGains": bass, "isUserPreset": false]]
        var current = try decodeReply()
        precondition(current.eqPresets?.first?.bandGains == bass && current.apps[0].eqBandGains == flat)

        func band(_ index: Int, _ gain: Double, appID: String = "music", peer: Int32 = 5) -> MixerRequest {
            MixerRequest(action: "setEQBand", clientID: "client", clientPID: 1, targetPID: peer,
                         kind: .app, id: appID, value: gain, band: index)
        }
        let first = band(0, 1)
        let latest = band(0, 2)
        let treble = band(9, -3)
        let preset = MixerRequest(action: "setEQPreset", clientID: "client", clientPID: 1,
                                  targetPID: 5, kind: .app, id: "music", presetID: "bass")
        precondition(latest.replaces(first))
        precondition(!treble.replaces(first) && !band(0, 2, appID: "browser").replaces(first))
        precondition(!band(0, 2, peer: 6).replaces(first) && !latest.replaces(preset))

        // The first bass edit precedes the preset and must be overwritten. The
        // treble drag follows the preset and must survive an older socket reply.
        for edit in [latest, preset, treble] { current.previewEQ(edit) }
        precondition(current.apps[0].eqBandGains == [6, 4, 2, 0, 0, 0, 0, 0, 0, -3])
        precondition(current.apps[1].eqBandGains == flat)
        print("PASS EQ snapshot compatibility, targeted drag coalescing and pending edit order")
    }

    @MainActor
    private static func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Missing directory event")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
